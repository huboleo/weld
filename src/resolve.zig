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
};

const Target = struct {
    name: []const u8,
    kind: description.Target.Kind,
    triple: []const u8,
    optimization: ?[]const u8,
    compiler_flags: []const []const u8,
    sources: Sources,
    include_args: []const []const u8,
    standards: std.EnumArray(Project.Language, []const u8),
    libraries: []const u32,
};

pub fn resolve(ctx: Context, project: Project, desc: Description) !Resolved {
    const targets = try ctx.arena.alloc(Target, desc.targets.len);
    for (targets, desc.targets, 0..) |*resolved, target, index| {
        const sources = try paths.expand(ctx, project, try desc.strings(ctx.arena, target.sources));
        resolved.* = .{
            .name = target.name.slice(desc.string_bytes),
            .kind = target.kind,
            .triple = targetTriple(target.target),
            .optimization = switch (target.optimization) {
                .unset => null,
                inline else => |level| "-" ++ @tagName(level),
            },
            .compiler_flags = try desc.strings(ctx.arena, target.compiler_flags),
            .sources = sources,
            .include_args = try includeArgs(ctx.arena, desc, @intCast(index), sources.directories),
            .standards = .init(.{
                .c = standardFlag(target.c_standard),
                .@"c++" = standardFlag(target.cpp_standard),
            }),
            .libraries = target.libraries.slice(desc.lists),
        };
    }

    return .{ .targets = targets };
}

fn targetTriple(target: description.TargetTriple) []const u8 {
    return switch (target.arch) {
        .unset => Zig.host_target,
        inline else => |arch| switch (target.os) {
            .unset => unreachable,
            inline else => |os| tripleFor(arch, os, target.abi),
        },
    };
}

fn tripleFor(comptime arch: description.Arch, comptime os: description.Os, abi: description.Abi) []const u8 {
    const prefix = @tagName(arch) ++ "-" ++ @tagName(os) ++ "-";
    const zig_arch = @field(std.Target.Cpu.Arch, @tagName(arch));
    const zig_os = @field(std.Target.Os.Tag, @tagName(os));
    const default_abi = comptime std.Target.Abi.default(zig_arch, zig_os);

    return switch (abi) {
        .unset => prefix ++ @tagName(default_abi),
        inline else => |a| prefix ++ @tagName(a),
    };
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

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc)).targets;
    try testing.expectEqualStrings(Zig.host_target, targets[0].triple);
    try testing.expectEqualStrings("x86_64-linux-musl", targets[1].triple);
    try testing.expectEqualStrings("arm-linux-musleabihf", targets[2].triple);
    try testing.expectEqualStrings("x86_64-windows-gnu", targets[3].triple);
    try testing.expectEqualStrings("aarch64-macos-none", targets[4].triple);
    try testing.expectEqualStrings("x86_64-linux-gnu", targets[5].triple);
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

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc)).targets;
    try testing.expect(targets[0].optimization == null);
    try testing.expectEqual(0, targets[0].compiler_flags.len);
    try testing.expectEqualStrings("-O0", targets[1].optimization.?);
    try testing.expectEqualDeep(flags, targets[1].compiler_flags);
    try testing.expectEqualStrings("-Os", targets[2].optimization.?);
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

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc)).targets;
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
    const first = try resolve(ctx, project, desc);
    try testing.expectEqual(1, first.targets[0].sources.files.len);

    try t.tmp.dir.writeFile(ctx.io, .{ .sub_path = "shapes.cpp", .data = "" });
    const second = try resolve(ctx, project, desc);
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

    try testing.expectError(error.AlreadyReported, resolve(ctx, Project.forTests(t.tmp.dir, .c), desc));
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

    const targets = (try resolve(ctx, Project.forTests(t.tmp.dir, .c), desc)).targets;
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "-I", "private/", "-I", "public/", "-I", "shapes/", "-I", "ui/", "-I", "math/",
    }), targets[0].include_args);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-I", "internal/", "-I", "ui/", "-I", "math/" }), targets[1].include_args);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-I", "math/" }), targets[3].include_args);
}
