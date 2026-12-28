const paths = @import("paths.zig");
const context = @import("context.zig");
const description = @import("description");
const Project = @import("Project.zig");

const Context = context.Context;
const Description = description.Description;
const Sources = paths.Sources;

pub const Resolved = struct {
    targets: []const Target,
};

const Target = struct {
    name: []const u8,
    kind: description.Target.Kind,
    sources: Sources,
    libraries: []const u32,
};

pub fn resolve(ctx: Context, project: Project, desc: Description) !Resolved {
    const targets = try ctx.arena.alloc(Target, desc.targets.len);
    for (targets, desc.targets) |*resolved, target| {
        resolved.* = .{
            .name = target.name.slice(desc.string_bytes),
            .kind = target.kind,
            .sources = try paths.expand(ctx, project, try desc.strings(ctx.arena, target.sources)),
            .libraries = target.libraries.slice(desc.lists),
        };
    }

    return .{ .targets = targets };
}

// ---------------------------------------------------------------- tests

const testing = @import("std").testing;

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
