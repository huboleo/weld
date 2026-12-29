const std = @import("std");
const context = @import("context.zig");
const Context = context.Context;
const Project = @import("Project.zig");

pub const Source = struct {
    path: []const u8,
    language: Project.Language,
};

/// What a target's `sources` stand for, relative to the project root.
pub const Sources = struct {
    /// Sorted and without duplicates.
    files: []const Source,
    /// The entries that are directories, passed to the compiler as `-iquote`. They keep the
    /// order of `sources`, because the first directory with a header wins.
    directories: []const []const u8,
};

/// Finds the source files that `paths` stand for: a file stands for itself, a directory for
/// every source under it, recursively. A path starting with `!` is left out of the directories,
/// but a file named on its own is always kept. Paths are relative to the project root
/// unless they are on another drive.
pub fn expand(ctx: Context, project: Project, paths: []const []const u8) !Sources {
    const dir = project.dir;
    const skip_at_root = [_][]const u8{ Project.script_names.get(project.language), "weld-out", ".git" };
    var files: std.ArrayList(Source) = .empty;
    var directories: std.ArrayList([]const u8) = .empty;
    var excluded: std.ArrayList([]const u8) = .empty;

    for (paths) |path| {
        if (!std.mem.startsWith(u8, path, "!")) continue;

        const excluded_path = path[1..];
        _ = dir.statFile(ctx.io, excluded_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try ctx.err.print("exclude '{s}' not found\n", .{excluded_path});
                return error.AlreadyReported;
            },
            else => return err,
        };
        try excluded.append(ctx.arena, try normalize(ctx, project, excluded_path));
    }

    for (paths) |path| {
        if (std.mem.startsWith(u8, path, "!")) continue;

        const stat = dir.statFile(ctx.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try ctx.err.print("source '{s}' not found\n", .{path});
                return error.AlreadyReported;
            },
            else => return err,
        };

        if (stat.kind == .directory) {
            const directory = try normalize(ctx, project, path);
            if (contains(directories.items, directory)) continue;
            try directories.append(ctx.arena, directory);
            const at_root = std.mem.eql(u8, directory, ".");

            var sub_dir = try dir.openDir(ctx.io, path, .{ .iterate = true });
            defer sub_dir.close(ctx.io);

            var walker = try sub_dir.walkSelectively(ctx.arena);
            defer walker.deinit();

            while (try walker.next(ctx.io)) |entry| {
                // Match the whole path so src/build.c and src/weld-out stay visible.
                if (at_root and contains(&skip_at_root, entry.path)) continue;
                switch (entry.kind) {
                    .directory => {
                        const dir_path = try std.fs.path.resolveAlloc(ctx.arena, &.{ directory, entry.path });
                        // Entered only here, so an excluded directory is never read.
                        if (!contains(excluded.items, dir_path)) try walker.enter(ctx.io, entry);
                    },
                    .file => {
                        // Checked first, so only sources get a path built.
                        const language = sourceLanguage(entry.path) orelse continue;
                        const file = try std.fs.path.resolveAlloc(ctx.arena, &.{ directory, entry.path });
                        if (!contains(excluded.items, file)) try files.append(ctx.arena, .{ .path = file, .language = language });
                    },
                    else => {},
                }
            }
        } else {
            const language = sourceLanguage(path) orelse {
                try ctx.err.print("source '{s}' has an unsupported file type\n", .{path});
                return error.AlreadyReported;
            };
            const file = try normalize(ctx, project, path);
            try files.append(ctx.arena, .{ .path = file, .language = language });
        }
    }

    std.mem.sort(Source, files.items, {}, lessThan);

    return .{
        .files = removeDuplicates(files.items),
        .directories = directories.items,
    };
}

fn normalize(ctx: Context, project: Project, path: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(ctx.arena, &.{path});
    const relative = try std.fs.path.relativeAlloc(ctx.arena, project.root, ctx.environ, project.root, path);
    return if (relative.len == 0) "." else relative;
}

fn contains(list: []const []const u8, path: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, path)) return true;
    }

    return false;
}

/// Moves the different files to the front of `files` and returns that part. `files` must be
/// sorted: equal paths are then next to each other, so comparing with the last kept one is enough.
fn removeDuplicates(files: []Source) []Source {
    var count: usize = 0;
    for (files) |file| {
        if (count > 0 and std.mem.eql(u8, file.path, files[count - 1].path)) continue;

        files[count] = file;
        count += 1;
    }

    return files[0..count];
}

fn sourceLanguage(path: []const u8) ?Project.Language {
    const extension = std.fs.path.extension(path);
    if (std.mem.eql(u8, extension, ".c")) return .c;
    if (std.mem.eql(u8, extension, ".cc") or
        std.mem.eql(u8, extension, ".cpp") or
        std.mem.eql(u8, extension, ".cxx") or
        std.mem.eql(u8, extension, ".c++"))
    {
        return .@"c++";
    }
    return null;
}

fn lessThan(_: void, a: Source, b: Source) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "sourceLanguage: C and C++ extensions" {
    try testing.expectEqual(Project.Language.c, sourceLanguage("main.c"));
    for ([_][]const u8{ "main.cc", "main.cpp", "main.cxx", "main.c++" }) |path| {
        try testing.expectEqual(Project.Language.@"c++", sourceLanguage(path));
    }
}

test "sourceLanguage: only the last extension of the file name counts" {
    try testing.expectEqual(Project.Language.c, sourceLanguage("src/net/http.c"));
    try testing.expectEqual(Project.Language.@"c++", sourceLanguage("parser.gen.cpp"));
    try testing.expect(sourceLanguage("main.c.txt") == null);
    try testing.expect(sourceLanguage("dir.c/README") == null);
}

test "sourceLanguage: everything else is not a source" {
    for ([_][]const u8{ "main.h", "main.hpp", "main.C", "Makefile", ".c", "" }) |path| {
        try testing.expect(sourceLanguage(path) == null);
    }
}

test "removeDuplicates: keeps one of each, in order" {
    const other: Source = .{ .path = "z.c", .language = .c };
    var files = [_]Source{ main_c, main_c, http_cpp, other, other, other };
    try testing.expectEqualDeep(@as([]const Source, &.{ main_c, http_cpp, other }), removeDuplicates(&files));
}

test "removeDuplicates: nothing to remove" {
    var files = [_]Source{ main_c, http_cpp };
    try testing.expectEqualDeep(@as([]const Source, &.{ main_c, http_cpp }), removeDuplicates(&files));
}

test "removeDuplicates: an empty list stays empty" {
    try testing.expectEqual(0, removeDuplicates(&.{}).len);
}

/// Creates empty files in `dir`, with the directories they need.
fn createFiles(dir: std.Io.Dir, paths: []const []const u8) !void {
    for (paths) |path| {
        if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
        try dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
}

/// `expand` returns paths in the system's own form: src/main.c, or src\main.c on Windows.
const main_c: Source = .{ .path = "src" ++ std.fs.path.sep_str ++ "main.c", .language = .c };
const http_cpp: Source = .{
    .path = "src" ++ std.fs.path.sep_str ++ "net" ++ std.fs.path.sep_str ++ "http.cpp",
    .language = .@"c++",
};

test "expand: a directory gives every source under it, sorted" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/net/http.cpp", "src/net/http.h", "src/main.c", "src/README", "other.c" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{"src/"});

    try testing.expectEqualDeep(@as([]const Source, &.{ main_c, http_cpp }), sources.files);
}

test "expand: absolute and relative sources and exclusions use the same paths" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    var project = Project.forTests(t.tmp.dir, .c);
    project.root = try project.dir.realPathFileAlloc(ctx.io, ".", ctx.arena);
    try createFiles(project.dir, &.{ "src/main.c", "src/net/http.cpp", "build.c" });
    const src = try std.fs.path.join(ctx.arena, &.{ project.root, "src" });
    const file = try std.fs.path.join(ctx.arena, &.{ src, "main.c" });
    const exclude = try std.mem.concat(ctx.arena, u8, &.{ "!", src, std.fs.path.sep_str, "net" });
    const sources = try expand(ctx, project, &.{ src, "src", file, "src/main.c", exclude });
    try testing.expectEqualDeep(@as([]const Source, &.{main_c}), sources.files);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"src"}), sources.directories);

    const root = try expand(ctx, project, &.{ project.root, "!src/net" });
    try testing.expectEqualStrings(".", root.directories[0]);
    try testing.expectEqualDeep(@as([]const Source, &.{main_c}), root.files);
}

test "expand: scanning the root skips only the project's own build script, output and Git directory" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const project = Project.forTests(t.tmp.dir, .c);

    const sep = std.fs.path.sep_str;
    const expected: []const []const u8 = &.{
        "main.c",
        "src" ++ sep ++ ".git" ++ sep ++ "nested.c",
        "src" ++ sep ++ "build.c",
        "src" ++ sep ++ "util.c",
        "src" ++ sep ++ "weld-out" ++ sep ++ "nested.c",
        "weld-output" ++ sep ++ "other.c",
    };
    try createFiles(t.tmp.dir, expected);
    try createFiles(t.tmp.dir, &.{ "build.c", "weld-out/generated.c", ".git/internal.c" });

    for ([_][]const u8{ ".", "./", "src/.." }) |root| {
        const sources = try expand(ctx, project, &.{root});
        try testing.expectEqual(expected.len, sources.files.len);
        for (expected, sources.files) |path, file| try testing.expectEqualStrings(path, file.path);
        try testing.expectEqualDeep(@as([]const []const u8, &.{"."}), sources.directories);
    }

    const explicit = try expand(ctx, project, &.{ ".", "build.c", "!main.c", "!src", "!weld-output" });
    try testing.expectEqualDeep(@as([]const Source, &.{.{ .path = "build.c", .language = .c }}), explicit.files);
}

test "expand: a file gives itself" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/main.c", "src/net/http.cpp" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{"src/main.c"});

    try testing.expectEqualDeep(@as([]const Source, &.{main_c}), sources.files);
    try testing.expectEqual(0, sources.directories.len); // only directory entries give -iquote
}

test "expand: a file found several times is returned once" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/main.c", "src/net/http.cpp" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{ "src/", "src", "./src", "src//net/", "src/main.c", "./src/main.c" });

    try testing.expectEqualDeep(@as([]const Source, &.{ main_c, http_cpp }), sources.files);
}

test "expand: each directory is returned once, in the order of sources" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/net/http.cpp", "lib/util.c" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{ "src/net/", "src/", "./src", "lib", "lib/util.c" });

    const src_net = "src" ++ std.fs.path.sep_str ++ "net";
    try testing.expectEqualDeep(@as([]const []const u8, &.{ src_net, "src", "lib" }), sources.directories);
}

test "expand: a directory without sources gives nothing" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{"include/app.h"});

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{"include/"});

    try testing.expectEqual(0, sources.files.len);
}

test "expand: a missing path is reported" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();

    try testing.expectError(error.AlreadyReported, expand(ctx, Project.forTests(t.tmp.dir, .c), &.{"src/"}));
    try testing.expectEqualStrings("source 'src/' not found\n", t.output.written());
}

test "expand: a named file that isn't a source is reported" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{"notes.txt"});

    try testing.expectError(error.AlreadyReported, expand(ctx, Project.forTests(t.tmp.dir, .c), &.{"notes.txt"}));
    try testing.expectEqualStrings("source 'notes.txt' has an unsupported file type\n", t.output.written());
}

test "expand: an excluded directory and an excluded file are left out" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/main.c", "src/net/http.cpp", "src/experimental/new.c", "src/old.c" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{ "src/", "!src/experimental/", "!src/old.c" });

    try testing.expectEqualDeep(@as([]const Source, &.{ main_c, http_cpp }), sources.files);
}

test "expand: an exclude matches however the path is written" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/main.c", "src/net/http.cpp" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{ "./src", "!src//net/" });

    try testing.expectEqualDeep(@as([]const Source, &.{main_c}), sources.files);
}

test "expand: a missing exclude is reported" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{"src/main.c"});

    try testing.expectError(error.AlreadyReported, expand(ctx, Project.forTests(t.tmp.dir, .c), &.{ "src/", "!src/exprimental/" }));
    try testing.expectEqualStrings("exclude 'src/exprimental/' not found\n", t.output.written());
}

test "expand: a file or directory named on its own is kept, whatever the order" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try createFiles(t.tmp.dir, &.{ "src/main.c", "src/net/http.cpp", "src/other.c" });

    const sources = try expand(ctx, Project.forTests(t.tmp.dir, .c), &.{ "!src/", "src/main.c", "!src/net/", "src/net/" });

    try testing.expectEqualDeep(@as([]const Source, &.{ main_c, http_cpp }), sources.files);
}
