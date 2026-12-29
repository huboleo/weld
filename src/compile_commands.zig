const std = @import("std");
const context = @import("context.zig");
const build_script = @import("build_script.zig");
const resolve = @import("resolve.zig");
const Home = @import("Home.zig");
const Project = @import("Project.zig");
const FileUpdate = @import("FileUpdate.zig");

const Context = context.Context;

const compile_commands_path = "weld-out/compile_commands.json";

/// How much JSON is collected before it's handed to `FileUpdate`.
const chunk_size = 64 * 1024;

const Entry = struct {
    directory: []const u8,
    file: []const u8,
    arguments: []const []const u8,
};

/// Zig's flags for clangd, one set per language (from `zig_flags.get`). They are passed in, so
/// that the tests don't depend on the machine's Zig.
const ZigFlags = @import("zig_flags.zig").Flags;

/// `home` holds the runtime the build script's entry points to.
pub fn write(ctx: Context, home: Home, project: Project, resolved: resolve.Resolved, zig_flags: ZigFlags) !void {
    var read_buffer: [64 * 1024]u8 = undefined;
    var file_update: FileUpdate = try .init(ctx.io, project.dir, compile_commands_path, &read_buffer);
    defer file_update.deinit();

    var output: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try json.beginArray();

    // The build script comes first, so clangd also knows how to read build.c or build.cpp.
    try json.write(Entry{
        .directory = project.root,
        .file = Project.script_names.get(project.language),
        .arguments = try std.mem.concat(ctx.arena, []const u8, &.{
            try build_script.compileCommand(ctx, home, project.language),
            switch (project.language) {
                .c => zig_flags.c_files,
                .@"c++" => zig_flags.cpp_files,
            },
        }),
    });

    for (resolved.targets) |target| {
        const sources = target.sources;
        const c_tail = try argumentsTail(ctx.arena, target.include_args, target.compiler_flags, zig_flags.c_files);
        const cpp_tail = try argumentsTail(ctx.arena, target.include_args, target.compiler_flags, zig_flags.cpp_files);

        for (sources.files) |file| {
            const is_c = file.language == .c;

            try json.beginObject();
            try json.objectField("directory");
            try json.write(project.root);
            try json.objectField("file");
            try json.write(file.path);
            try json.objectField("arguments");

            try json.beginArray();
            try json.write(if (is_c) "clang" else "clang++");
            try json.write(target.standards.get(file.language));
            if (target.optimization) |flag| try json.write(flag);
            try json.write("-c");
            try json.write(file.path);

            // The rest is the same for the whole target, so it gets copied in as ready JSON.
            const tail = if (is_c) c_tail else cpp_tail;
            if (tail.len > 0) {
                try json.beginWriteRaw();
                try output.writer.writeAll(tail);
                json.endWriteRaw();
            }

            try json.endArray();

            try json.endObject();

            // The JSON so far goes to the update, so the buffer never holds more than about one chunk.
            if (output.written().len >= chunk_size) {
                try file_update.push(output.written());
                output.clearRetainingCapacity();
            }
        }
    }

    try json.endArray();

    try file_update.push(output.written());
    try file_update.finish();
}

/// The arguments after the file, the same for every file of `target` in one language. Returned as
/// ready JSON values without the surrounding brackets, so `write` can copy them into each file's
/// array, e.g. `"-I","include/","-iquote","src"`.
fn argumentsTail(arena: std.mem.Allocator, include_args: []const []const u8, compiler_flags: []const []const u8, zig_flags: []const []const u8) ![]const u8 {
    // Its own writer, so the tail is built once per target, not once per file.
    var bytes: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &bytes.writer };
    // A real array, so Stringify puts the commas and escapes the strings.
    try json.beginArray();

    for (include_args) |arg| try json.write(arg);
    for (compiler_flags) |flag| try json.write(flag);
    for (zig_flags) |flag| try json.write(flag);
    try json.endArray();

    // Cuts off the `[` and the `]`. An empty array `[]` gives "".
    return bytes.written()[1 .. bytes.written().len - 1];
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const testContext = context.testContext;

const description = @import("description");
const TextTarget = description.TextTarget;

fn resolveAndWrite(ctx: Context, project: Project, targets: []const TextTarget, flags: ZigFlags) !void {
    const desc = try description.fromText(ctx.arena, targets);
    const resolved = try resolve.resolve(ctx, project, desc, null);
    try write(ctx, Home.for_tests, project, resolved, flags);
}

fn testTarget(sources: []const []const u8, includes: []const []const u8) TextTarget {
    return .{ .sources = sources, .includes = includes };
}

/// Checks the arguments `write` gives the first file of `targets[0]`. The targets' sources are
/// created first, empty: a path ending in `/` as a folder, any other as a file.
fn expectArguments(expected: []const []const u8, targets: []const TextTarget) !void {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.createDirPath(testing.io, "weld-out");
    for (targets) |target| {
        for (target.sources) |source| {
            if (std.mem.endsWith(u8, source, "/")) {
                try t.tmp.dir.createDirPath(testing.io, source);
            } else {
                try t.tmp.dir.writeFile(testing.io, .{ .sub_path = source, .data = "" });
            }
        }
    }

    try resolveAndWrite(ctx, Project.forTests(t.tmp.dir, .c), targets, no_zig_flags);

    const json = try t.tmp.dir.readFileAlloc(testing.io, compile_commands_path, ctx.arena, .unlimited);
    const entries = try std.json.parseFromSliceLeaky([]const Entry, ctx.arena, json, .{});
    // Entry 0 is the build script.
    try testing.expectEqualDeep(expected, entries[1].arguments);
}

const no_zig_flags: ZigFlags = .{ .c_files = &.{}, .cpp_files = &.{} };

// Stand-ins for Zig's real flags, which depend on the machine.
const test_zig_flags: ZigFlags = .{ .c_files = &.{"--zig-c"}, .cpp_files = &.{"--zig-cpp"} };

test "write: C files use clang, C++ files clang++" {
    try expectArguments(&.{ "clang", "-std=gnu17", "-c", "main.c" }, &.{testTarget(&.{"main.c"}, &.{})});
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.cc" }, &.{testTarget(&.{"main.cc"}, &.{})});
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.cpp" }, &.{testTarget(&.{"main.cpp"}, &.{})});
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.cxx" }, &.{testTarget(&.{"main.cxx"}, &.{})});
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.c++" }, &.{testTarget(&.{"main.c++"}, &.{})});
}

test "write: the standards come from the target" {
    var target = testTarget(&.{"main.c"}, &.{});
    target.c_standard = .c11;
    target.cpp_standard = .@"c++20";
    try expectArguments(&.{ "clang", "-std=c11", "-c", "main.c" }, &.{target});

    target.sources = &.{"main.cpp"};
    try expectArguments(&.{ "clang++", "-std=c++20", "-c", "main.cpp" }, &.{target});
}

test "write: explicit optimization and compiler flags keep argument boundaries and order" {
    var target = testTarget(&.{"main.c"}, &.{});
    target.optimization = .O0;
    target.compiler_flags = &.{ "-Wall", "-DNAME=two words", "-Wall" };
    try expectArguments(&.{
        "clang", "-std=gnu17", "-O0", "-c", "main.c", "-Wall", "-DNAME=two words", "-Wall",
    }, &.{target});
}

test "write: every include gets its own -I, in order" {
    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "include/" },
        &.{testTarget(&.{"main.c"}, &.{"include/"})},
    );
    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "include/", "-I", "deps/json/" },
        &.{testTarget(&.{"main.c"}, &.{ "include/", "deps/json/" })},
    );
}

test "write: a target's own public includes get -I too, after its includes" {
    var target = testTarget(&.{"main.c"}, &.{"internal/"});
    target.public_includes = &.{"include/"};

    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "internal/", "-I", "include/" },
        &.{target},
    );
}

test "write: linked libraries' includes come after the target's own" {
    var app = testTarget(&.{"main.c"}, &.{"internal/"});
    app.libraries = &.{1};
    app.public_includes = &.{"include/"};
    // A library without sources: only its public includes matter here.
    var shapes = testTarget(&.{}, &.{});
    shapes.kind = .library;
    shapes.public_includes = &.{"shapes/include/"};

    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "internal/", "-I", "include/", "-I", "shapes/include/" },
        &.{ app, shapes },
    );
}

test "write: every source directory gets its own -iquote, after the includes" {
    // Empty folders next to a root file: the file's path has no separator, so it's the same on
    // Windows.
    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "my headers/", "-iquote", "src", "-iquote", "my lib" },
        &.{testTarget(&.{ "main.c", "src/", "my lib/" }, &.{"my headers/"})},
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

    try resolveAndWrite(ctx, project, &.{
        testTarget(&.{"src/"}, &.{"include/"}),
        testTarget(&.{"net/"}, &.{}),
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
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.createDirPath(testing.io, "weld-out");

    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "build.cpp", .data = "" });
    try resolveAndWrite(ctx, Project.forTests(t.tmp.dir, .@"c++"), &.{testTarget(&.{"."}, &.{})}, test_zig_flags);

    const json = try t.tmp.dir.readFileAlloc(testing.io, compile_commands_path, ctx.arena, .unlimited);
    const entries = try std.json.parseFromSliceLeaky([]const Entry, ctx.arena, json, .{});

    try testing.expectEqual(1, entries.len);
    try testing.expectEqualStrings("build.cpp", entries[0].file);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "clang++", "-std=c++23", "-isystem", test_runtime_include, "-c", "build.cpp", "--zig-cpp" }),
        entries[0].arguments,
    );
}

test "write: the same content keeps the file, a new source replaces it" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.createDirPath(testing.io, "weld-out");
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.c", .data = "" });
    const project = Project.forTests(t.tmp.dir, .c);
    const no_targets: resolve.Resolved = .{ .targets = &.{} };

    try write(ctx, Home.for_tests, project, no_targets, test_zig_flags);
    // Set far in the past, so any write, even one in the same clock tick, changes it.
    const old_mtime: std.Io.Timestamp = .fromNanoseconds(1_000_000_000 * std.time.ns_per_s);
    try t.tmp.dir.setTimestamps(testing.io, compile_commands_path, .{ .modify_timestamp = .{ .new = old_mtime } });

    try write(ctx, Home.for_tests, project, no_targets, test_zig_flags);
    try testing.expectEqual(old_mtime, (try t.tmp.dir.statFile(testing.io, compile_commands_path, .{})).mtime);

    try resolveAndWrite(ctx, project, &.{testTarget(&.{"main.c"}, &.{})}, test_zig_flags);
    try testing.expect(!std.meta.eql(old_mtime, (try t.tmp.dir.statFile(testing.io, compile_commands_path, .{})).mtime));
}

test "write: a missing source is reported and no file is written" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.createDirPath(testing.io, "weld-out");

    try testing.expectError(error.AlreadyReported, resolveAndWrite(ctx, Project.forTests(t.tmp.dir, .c), &.{testTarget(&.{"src/"}, &.{})}, test_zig_flags));

    try testing.expectEqualStrings("source 'src/' not found\n", t.output.written());
    try testing.expectError(error.FileNotFound, t.tmp.dir.statFile(testing.io, compile_commands_path, .{}));
}

test "a missing source in a later target leaves the existing compilation database intact" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.createDirPath(ctx.io, "weld-out");
    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = compile_commands_path, .data = "[]" });
    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = "main.c", .data = "" });

    try testing.expectError(error.AlreadyReported, resolveAndWrite(ctx, Project.forTests(t.tmp.dir, .c), &.{
        testTarget(&.{"main.c"}, &.{}),
        .{ .name = "math", .kind = .library, .sources = &.{"missing.c"} },
    }, test_zig_flags));

    const json = try t.tmp.dir.readFileAlloc(ctx.io, compile_commands_path, ctx.arena, .unlimited);
    try testing.expectEqualStrings("[]", json);
}
