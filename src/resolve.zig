const builtin = @import("builtin");
const std = @import("std");
const paths = @import("paths.zig");
const context = @import("context.zig");
const description = @import("description");
const Project = @import("Project.zig");
const Zig = @import("Zig.zig");

const Context = context.Context;
const Description = description.Description;
const Sources = paths.Sources;

pub const Resolved = struct {
    targets: []const Target,
    profile_name: ?[]const u8 = null,
};

const Target = struct {
    name: []const u8,
    output_path: []const u8,
    kind: description.Target.Kind,
    platform: description.Platform,
    optimization: ?[]const u8,
    compiler_flags: []const []const u8,
    sources: Sources,
    include_args: []const []const u8,
    standards: std.EnumArray(Project.Language, []const u8),
    libraries: []const u32,

    fn finalPath(target: Target, arena: std.mem.Allocator, out_dir: []const u8, profile: []const u8) ![]const u8 {
        const path = target.output_path;
        const name = std.fs.path.basename(path);
        const p = target.platform;
        const filename = switch (target.kind) {
            .executable => try std.mem.concat(arena, u8, &.{
                name, p.os.exeFileExt(p.arch),
            }),
            .library => try std.mem.concat(arena, u8, &.{
                p.os.libPrefix(p.abi), name, p.os.staticLibSuffix(p.abi),
            }),
        };
        const dir = if (target.kind == .library) "lib" else "bin";
        const final = try std.fs.path.join(arena, &.{ out_dir, dir, profile, std.fs.path.dirname(path) orelse "", filename });
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, final, '/', std.fs.path.sep);
        return final;
    }
};

fn selectProfile(ctx: Context, desc: Description, requested: ?[]const u8) !?description.Profile {
    if (requested) |name| {
        for (desc.profiles) |profile| {
            if (std.ascii.eqlIgnoreCase(profile.name.slice(desc.string_bytes), name)) return profile;
        }
        try ctx.err.print("unknown profile '{s}'\n", .{name});
        return error.AlreadyReported;
    }
    if (desc.default_profile) |index| return desc.profiles[index];
    return null;
}

pub fn resolve(ctx: Context, project: Project, desc: Description, profile_name: ?[]const u8) !Resolved {
    const profile = try selectProfile(ctx, desc, profile_name);
    const profile_optimization = if (profile) |p| p.optimization else description.Optimization.unset;
    const profile_flags = if (profile) |p| try desc.strings(ctx.arena, p.compiler_flags) else &.{};

    const targets = try ctx.arena.alloc(Target, desc.targets.len);
    for (targets, desc.targets, 0..) |*resolved, target, index| {
        const sources = try paths.expand(ctx, project, try desc.strings(ctx.arena, target.sources));
        const name = target.name.slice(desc.string_bytes);
        const output_path = target.output_path.slice(desc.string_bytes);
        const optimization = if (profile_optimization == .unset) target.optimization else profile_optimization;
        const target_flags = try desc.strings(ctx.arena, target.compiler_flags);
        resolved.* = .{
            .name = name,
            .output_path = if (output_path.len == 0) name else output_path,
            .kind = target.kind,
            .platform = .init(target.target),
            .optimization = switch (optimization) {
                .unset => null,
                inline else => |level| "-" ++ @tagName(level),
            },
            .compiler_flags = if (profile_flags.len == 0)
                target_flags
            else if (target_flags.len == 0)
                profile_flags
            else
                try std.mem.concat(ctx.arena, []const u8, &.{ target_flags, profile_flags }),
            .sources = sources,
            .include_args = try includeArgs(ctx.arena, desc, @intCast(index), sources.directories),
            .standards = .init(.{
                .c = standardFlag(target.c_standard),
                .@"c++" = standardFlag(target.cpp_standard),
            }),
            .libraries = target.libraries.slice(desc.lists),
        };
    }

    return .{
        .targets = targets,
        .profile_name = if (profile) |p| p.name.slice(desc.string_bytes) else null,
    };
}

pub const TargetOutputs = struct {
    final_path: []const u8,
    /// Same order as sources.files.
    objects: []const []const u8,
};

/// Only builds need output paths. Planning never creates directories.
pub fn planOutputs(ctx: Context, project: Project, resolved: Resolved) ![]const TargetOutputs {
    const arena = ctx.arena;
    const outputs = try arena.alloc(TargetOutputs, resolved.targets.len);
    const profile = resolved.profile_name orelse "";
    var files: OutputPaths = .empty;
    for (resolved.targets, outputs) |target, *output| {
        const final = try target.finalPath(arena, project.out_dir, profile);
        try checkOutputCollision(ctx, &files, final, target.name);
        const objects = try arena.alloc([]const u8, target.sources.files.len);
        for (target.sources.files, objects) |source, *object| {
            // paths.expand has already normalized the source using host separators.
            if (std.fs.path.isAbsolute(source.path) or
                std.mem.startsWith(u8, source.path, ".." ++ std.fs.path.sep_str) or
                (builtin.os.tag == .windows and std.mem.findScalar(u8, source.path, ':') != null))
            {
                try ctx.err.print("target '{s}': source '{s}' must be inside the project\n", .{ target.name, source.path });
                return error.AlreadyReported;
            }
            const relative = try std.mem.concat(arena, u8, &.{ source.path, ".o" });
            object.* = try std.fs.path.join(arena, &.{ project.out_dir, "obj", profile, target.name, relative });
            try checkOutputCollision(ctx, &files, object.*, target.name);
        }
        output.* = .{ .final_path = final, .objects = objects };
    }
    return outputs;
}

const OutputPaths = std.StringHashMapUnmanaged(enum { file, directory });

fn checkOutputCollision(ctx: Context, files: *OutputPaths, path: []const u8, target: []const u8) !void {
    const key = try std.ascii.allocLowerString(ctx.arena, path);
    var part: []const u8 = key;
    while (true) {
        const entry = try files.getOrPut(ctx.arena, part);
        const is_file = part.len == key.len;
        if (entry.found_existing) {
            if (!is_file and entry.value_ptr.* == .directory) break;
            try ctx.err.print("target '{s}': output conflict at '{s}'\n", .{ target, path[0..part.len] });
            return error.AlreadyReported;
        }
        entry.value_ptr.* = if (is_file) .file else .directory;
        part = std.fs.path.dirname(part) orelse break;
    }
}

/// Private includes come first. Walk breadth first so nearer libraries win when headers share a name.
fn includeArgs(arena: std.mem.Allocator, desc: Description, index: u32, directories: []const []const u8) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    for (try desc.strings(arena, desc.targets[index].includes)) |path| {
        try args.appendSlice(arena, &.{ "-I", path });
    }

    var visited: std.bit_set.Dynamic = try .initEmpty(arena, desc.targets.len);
    visited.set(index);
    var queue: std.ArrayList(u32) = .empty;
    try queue.append(arena, index);

    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const target = desc.targets[queue.items[next]];
        for (try desc.strings(arena, target.public_includes)) |path| {
            try args.appendSlice(arena, &.{ "-I", path });
        }
        for (target.libraries.slice(desc.lists)) |library| {
            if (visited.isSet(library)) continue;
            visited.set(library);
            try queue.append(arena, library);
        }
    }

    // Only quoted includes should search source directories.
    for (directories) |directory| {
        try args.appendSlice(arena, &.{ "-iquote", directory });
    }
    return args.items;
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

test "resolve: omitted targets use the host and custom targets default only the ABI" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const desc = try description.fromText(ctx.arena, &.{
        .{},
        .{ .name = "linux", .target = .{ .arch = .x86_64, .os = .linux } },
        .{ .name = "arm", .target = .{ .arch = .arm, .os = .linux } },
        .{ .name = "windows", .target = .{ .arch = .x86_64, .os = .windows } },
        .{ .name = "mac", .target = .{ .arch = .aarch64, .os = .macos } },
        .{ .name = "gnu", .kind = .library, .target = .{ .arch = .x86_64, .os = .linux, .abi = .gnu } },
    });

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc, null)).targets;
    try testing.expectEqualStrings(Zig.host_target, try targets[0].platform.triple(ctx.arena));
    try testing.expectEqualStrings("x86_64-linux-musl", try targets[1].platform.triple(ctx.arena));
    try testing.expectEqualStrings("arm-linux-musleabihf", try targets[2].platform.triple(ctx.arena));
    try testing.expectEqualStrings("x86_64-windows-gnu", try targets[3].platform.triple(ctx.arena));
    try testing.expectEqualStrings("aarch64-macos-none", try targets[4].platform.triple(ctx.arena));
    try testing.expectEqualStrings("x86_64-linux-gnu", try targets[5].platform.triple(ctx.arena));
}

test "resolve: optimization and compiler flags belong to each target" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const flags: []const []const u8 = &.{ "-Wall", "-include", "my header.h", "-Wall" };
    const desc = try description.fromText(ctx.arena, &.{
        .{ .libraries = &.{1} },
        .{ .name = "math", .kind = .library, .optimization = .O0, .compiler_flags = flags },
        .{ .name = "tool", .optimization = .Os },
    });

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc, null)).targets;
    try testing.expect(targets[0].optimization == null);
    try testing.expectEqual(0, targets[0].compiler_flags.len);
    try testing.expectEqualStrings("-O0", targets[1].optimization.?);
    try testing.expectEqualDeep(flags, targets[1].compiler_flags);
    try testing.expectEqualStrings("-Os", targets[2].optimization.?);
}

test "resolve: switching profiles applies settings to the whole project" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const project = Project.forTests(t.tmp.dir, .c);
    try project.dir.writeFile(ctx.io, .{ .sub_path = "main.c", .data = "" });
    const linux: description.TargetTriple = .{ .arch = .x86_64, .os = .linux };
    var desc = try description.fromText(ctx.arena, &.{
        .{ .target = linux, .sources = &.{"main.c"}, .optimization = .Os, .compiler_flags = &.{"-Wall"}, .libraries = &.{1} },
        .{ .target = linux, .kind = .library, .name = "math", .output_path = "tools/math" },
    });

    var table: @import("serialize").StringTable = .{};
    try table.bytes.appendSlice(ctx.arena, desc.string_bytes);
    try table.lists.appendSlice(ctx.arena, desc.lists);
    desc.profiles = &.{
        .{ .name = try table.addString(ctx.arena, "checks"), .optimization = .unset, .compiler_flags = try table.addStringList(ctx.arena, &.{"-Wextra"}) },
        .{ .name = try table.addString(ctx.arena, "debug"), .optimization = .O0, .compiler_flags = try table.addStringList(ctx.arena, &.{ "-g", "-Wall" }) },
    };
    desc.string_bytes = table.bytes.items;
    desc.lists = table.lists.items;

    const plain = try resolve(ctx, project, desc, null);
    try testing.expect(plain.profile_name == null);
    try testing.expectEqual(1, plain.targets[0].compiler_flags.len);

    desc.default_profile = 1;
    const debug = try resolve(ctx, project, desc, null);
    try testing.expectEqualStrings("debug", debug.profile_name.?);
    for (debug.targets) |target| try testing.expectEqualStrings("-O0", target.optimization.?);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-Wall", "-g", "-Wall" }), debug.targets[0].compiler_flags);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-g", "-Wall" }), debug.targets[1].compiler_flags);

    const outputs = try planOutputs(ctx, project, debug);
    const join = std.fs.path.join;
    try testing.expectEqualStrings(try join(ctx.arena, &.{ "weld-out", "bin", "debug", "app" }), outputs[0].final_path);
    try testing.expectEqualStrings(try join(ctx.arena, &.{ "weld-out", "lib", "debug", "tools", "libmath.a" }), outputs[1].final_path);
    try testing.expectEqualStrings(try join(ctx.arena, &.{ "weld-out", "obj", "debug", "app", "main.c.o" }), outputs[0].objects[0]);

    const checks = try resolve(ctx, project, desc, "CHECKS");
    try testing.expectEqualStrings("checks", checks.profile_name.?);
    try testing.expectEqualStrings("-Os", checks.targets[0].optimization.?);
    try testing.expect(checks.targets[1].optimization == null);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-Wall", "-Wextra" }), checks.targets[0].compiler_flags);

    try testing.expectError(error.AlreadyReported, resolve(ctx, project, desc, "missing"));
    try testing.expectEqualStrings("unknown profile 'missing'\n", t.output.written());
}

test "resolve: library indices keep pointing to the right targets in link order" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const desc = try description.fromText(ctx.arena, &.{
        .{ .name = "app", .libraries = &.{ 2, 1 } },
        .{ .kind = .library, .name = "math" },
        .{ .kind = .library, .name = "shapes" },
    });

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc, null)).targets;
    try testing.expectEqual(3, targets.len);
    try testing.expectEqualStrings("app", targets[0].name);
    try testing.expectEqual(.library, targets[1].kind);
    try testing.expectEqualStrings("math", targets[1].name);
    try testing.expectEqualStrings("shapes", targets[2].name);
    try testing.expectEqualSlices(u32, &.{ 2, 1 }, targets[0].libraries);
}

test "resolve: the same description picks up a new C++ file in a C project" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const project = Project.forTests(t.tmp.dir, .c);
    const desc = try description.fromText(ctx.arena, &.{.{ .sources = &.{"."} }});

    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = "main.c", .data = "" });
    const first = try resolve(ctx, project, desc, null);
    try testing.expectEqual(1, first.targets[0].sources.files.len);

    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = "shapes.cpp", .data = "" });
    const second = try resolve(ctx, project, desc, null);
    const sources = second.targets[0].sources;
    try testing.expectEqualStrings(".", sources.directories[0]);
    try testing.expectEqualDeep(@as([]const paths.Source, &.{
        .{ .path = "main.c", .language = .c },
        .{ .path = "shapes.cpp", .language = .@"c++" },
    }), sources.files);
}

test "resolve: a missing source in a later target fails the whole resolution" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = "main.c", .data = "" });
    const desc = try description.fromText(ctx.arena, &.{
        .{ .sources = &.{"main.c"} },
        .{ .kind = .library, .name = "math", .sources = &.{"missing.c"} },
    });

    try testing.expectError(error.AlreadyReported, resolve(ctx, Project.forTests(t.tmp.dir, .c), desc, null));
    try testing.expectEqualStrings("source 'missing.c' not found\n", t.output.written());
}

test "resolve: includes follow search order and a shared library contributes only once" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    // Both shapes and ui link math.
    const desc = try description.fromText(ctx.arena, &.{
        .{ .includes = &.{"private/"}, .public_includes = &.{"public/"}, .libraries = &.{ 2, 1 } },
        .{ .kind = .library, .includes = &.{"internal/"}, .public_includes = &.{"ui/"}, .libraries = &.{3} },
        .{ .kind = .library, .public_includes = &.{"shapes/"}, .libraries = &.{3} },
        .{ .kind = .library, .public_includes = &.{"math/"} },
    });

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc, null)).targets;
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "-I", "private/", "-I", "public/", "-I", "shapes/", "-I", "ui/", "-I", "math/",
    }), targets[0].include_args);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-I", "internal/", "-I", "ui/", "-I", "math/" }), targets[1].include_args);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-I", "math/" }), targets[3].include_args);
}

test "finalPath: only the filename follows the target platform" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const project = Project.forTests(t.tmp.dir, .c);
    const windows: description.TargetTriple = .{ .arch = .x86_64, .os = .windows };
    const desc = try description.fromText(ctx.arena, &.{
        .{ .name = "app", .target = windows },
        .{ .name = "win", .target = windows, .kind = .library, .output_path = "tools/core/math" },
        .{ .name = "unix", .kind = .library, .output_path = "tools/core/math", .target = .{ .arch = .arm, .os = .linux } },
    });
    const targets = (try resolve(ctx, project, desc, null)).targets;
    const sep = std.fs.path.sep_str;
    try testing.expectEqualStrings("bin" ++ sep ++ "app.exe", try targets[0].finalPath(ctx.arena, "", ""));
    try testing.expectEqualStrings("lib" ++ sep ++ "tools" ++ sep ++ "core" ++ sep ++ "math.lib", try targets[1].finalPath(ctx.arena, "", ""));
    try testing.expectEqualStrings("lib" ++ sep ++ "tools" ++ sep ++ "core" ++ sep ++ "libmath.a", try targets[2].finalPath(ctx.arena, "", ""));
}

test "planOutputs: mirror sources under each target without creating directories" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    var project = Project.forTests(t.tmp.dir, .c);
    project.root = try project.dir.realPathFileAlloc(ctx.io, ".", ctx.arena);
    try project.dir.createDirPath(ctx.io, "src");
    try project.dir.createDirPath(ctx.io, "other");
    for ([_][]const u8{ "src/main.c", "src/main.cpp", "other/main.c" }) |path| {
        try project.dir.writeFile(ctx.io, .{ .sub_path = path, .data = "" });
    }
    const absolute = try std.fs.path.join(ctx.arena, &.{ project.root, "src", "main.c" });
    const desc = try description.fromText(ctx.arena, &.{
        .{ .sources = &.{ "src", "other" }, .output_path = "tools/demo", .target = .{ .arch = .x86_64, .os = .linux } },
        .{ .name = "test", .sources = &.{absolute} },
    });
    const outputs = try planOutputs(ctx, project, try resolve(ctx, project, desc, null));
    const join = std.fs.path.join;
    try testing.expectEqualStrings(try join(ctx.arena, &.{ "weld-out", "bin", "tools", "demo" }), outputs[0].final_path);
    const app = try join(ctx.arena, &.{ "weld-out", "obj", "app" });
    try testing.expectEqualStrings(try join(ctx.arena, &.{ app, "other", "main.c.o" }), outputs[0].objects[0]);
    try testing.expectEqualStrings(try join(ctx.arena, &.{ app, "src", "main.c.o" }), outputs[0].objects[1]);
    try testing.expectEqualStrings(try join(ctx.arena, &.{ app, "src", "main.cpp.o" }), outputs[0].objects[2]);
    try testing.expectEqualStrings(try join(ctx.arena, &.{ "weld-out", "obj", "test", "src", "main.c.o" }), outputs[1].objects[0]);
    try testing.expect(!try context.existsIn(ctx, project.dir, project.out_dir));
}
test "planOutputs: external sources remain available to the editor" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = "outside.c", .data = "" });
    try t.tmp.dir.createDirPath(ctx.io, "project");
    var dir = try t.tmp.dir.openDir(ctx.io, "project", .{});
    defer dir.close(ctx.io);
    var project = Project.forTests(dir, .c);
    project.root = try dir.realPathFileAlloc(ctx.io, ".", ctx.arena);
    const absolute = try t.tmp.dir.realPathFileAlloc(ctx.io, "outside.c", ctx.arena);
    for ([_][]const u8{ "../outside.c", absolute }) |source| {
        const desc = try description.fromText(ctx.arena, &.{.{ .sources = &.{source} }});
        const resolved = try resolve(ctx, project, desc, null);
        try testing.expectError(error.AlreadyReported, planOutputs(ctx, project, resolved));
    }
}

test "planOutputs: final paths must be unique after platform naming" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    const project = Project.forTests(t.tmp.dir, .c);
    const linux: description.TargetTriple = .{ .arch = .x86_64, .os = .linux };
    const windows: description.TargetTriple = .{ .arch = .x86_64, .os = .windows };
    const app: description.TextTarget = .{ .target = linux, .output_path = "tools/app.exe" };
    for ([_]description.TextTarget{
        .{ .name = "win", .target = windows, .output_path = "tools/app" },
        .{ .name = "parent", .target = linux, .output_path = "tools" },
        .{ .name = "child", .target = linux, .output_path = "tools/app.exe/a" },
    }) |other| {
        const desc = try description.fromText(ctx.arena, &.{ app, other });
        try testing.expectError(error.AlreadyReported, planOutputs(ctx, project, try resolve(ctx, project, desc, null)));
    }
}

test "planOutputs: absolute and relative spellings produce one object" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();
    var project = Project.forTests(t.tmp.dir, .c);
    project.root = try project.dir.realPathFileAlloc(ctx.io, ".", ctx.arena);
    try project.dir.writeFile(ctx.io, .{ .sub_path = "main.c", .data = "" });
    const absolute = try std.fs.path.join(ctx.arena, &.{ project.root, "main.c" });
    const desc = try description.fromText(ctx.arena, &.{.{ .sources = &.{ absolute, "main.c" } }});
    const outputs = try planOutputs(ctx, project, try resolve(ctx, project, desc, null));
    try testing.expectEqual(1, outputs[0].objects.len);
}
