//! The build description: what a build script declares. The runtime writes it with `serialize`,
//! and weld reads it back. Used by runtime/ and src/.

const std = @import("std");
const serialize = @import("serialize");
const String = serialize.StringTable.String;
const List = serialize.StringTable.List;

pub const Description = struct {
    /// The file's first 4 bytes, "wdsc" (weld description).
    pub const magic: u32 = @bitCast(@as([4]u8, "wdsc".*));
    /// Bumped when the layout changes, so weld reruns the script instead of misreading the file.
    pub const version: u32 = 1;

    string_bytes: []const u8,
    lists: []const u32,
    targets: []const Target,
    links: []const Link,

    pub fn strings(desc: Description, arena: std.mem.Allocator, list: List) ![]const []const u8 {
        const positions = list.slice(desc.lists);
        const texts = try arena.alloc([]const u8, positions.len);
        for (texts, positions) |*text, position| {
            const string: String = @fromBackingInt(position);
            text.* = string.slice(desc.string_bytes);
        }
        return texts;
    }

    /// Reads a description written by `serialize.write` and checks its values.
    pub fn read(arena: std.mem.Allocator, reader: *std.Io.Reader, size: u64) !Description {
        const desc = try serialize.read(Description, arena, reader, size);
        try desc.check();
        return desc;
    }

    /// Checks the values of a description read from disk: `serialize.read` only checked the sizes.
    /// After this, the rest of weld can use every position and value without checking it.
    pub fn check(desc: Description) error{InvalidDescription}!void {
        // Every string ends with a 0, so the last byte must be one. Without targets there's no text.
        if (desc.string_bytes.len > 0 and desc.string_bytes[desc.string_bytes.len - 1] != 0) {
            return error.InvalidDescription;
        }

        // Every position points inside its array: names and list items into `string_bytes`, lists
        // into `lists`, with all their items.
        for (desc.targets) |target| {
            if (@backingInt(target.name) >= desc.string_bytes.len) return error.InvalidDescription;

            for ([_]List{ target.sources, target.includes, target.public_includes }) |list| {
                const start = @backingInt(list);
                if (start >= desc.lists.len) return error.InvalidDescription;
                // The length, then that many items, must fit in what's left after `start`.
                if (desc.lists[start] > desc.lists.len - start - 1) return error.InvalidDescription;

                for (list.slice(desc.lists)) |position| {
                    if (position >= desc.string_bytes.len) return error.InvalidDescription;
                }
            }

            // Only the values an enum lists: a `switch` on any other is undefined behavior.
            if (std.enums.fromInt(Target.Kind, @backingInt(target.kind)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(CStandard, @backingInt(target.c_standard)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(CppStandard, @backingInt(target.cpp_standard)) == null) return error.InvalidDescription;
        }

        // Both ends of a link are targets.
        for (desc.links) |link| {
            if (link.from >= desc.targets.len or link.to >= desc.targets.len) return error.InvalidDescription;
        }
    }
};

/// targets[from] links targets[to]. Indices into Description.targets.
pub const Link = extern struct {
    from: u32,
    to: u32,
};

pub const Target = extern struct {
    kind: Kind,
    name: String,
    sources: List,
    includes: List,
    public_includes: List,
    c_standard: CStandard,
    cpp_standard: CppStandard,

    pub const Kind = enum(u32) { executable, library };
};

// The names are the values of the compiler's -std flag. The numbers are the ones in build.h, where
// 0 means that the script didn't choose a standard.

pub const CStandard = enum(c_uint) {
    c99 = 1,
    c11,
    c17,
    c23,
    gnu99,
    gnu11,
    gnu17,
    gnu23,
};

pub const CppStandard = enum(c_uint) {
    @"c++11" = 1,
    @"c++14",
    @"c++17",
    @"c++20",
    @"c++23",
};

/// Whether `name` can be a target's name: only letters, digits, `_`, `-` and `.`, and no `.` or
/// `-` at the start. Names become paths in weld-out/, so this keeps them out of other directories
/// (`../foo`, `a/b`) and rules out `.` and `..`. A leading `-` would look like a flag on the
/// command line (`weld build -app`) and to the compiler.
pub fn isValidName(name: []const u8) bool {
    for (name) |character| {
        if (std.ascii.isAlphanumeric(character)) continue;

        switch (character) {
            '_', '-', '.' => continue,
            else => return false,
        }
    }

    return !std.mem.startsWith(u8, name, ".") and !std.mem.startsWith(u8, name, "-");
}

/// For tests: a target with its text instead of positions, so tests can write targets directly.
/// The defaults are an executable named "app" with the runtime's default standards.
pub const TextTarget = struct {
    kind: Target.Kind = .executable,
    name: []const u8 = "app",
    sources: []const []const u8 = &.{},
    includes: []const []const u8 = &.{},
    public_includes: []const []const u8 = &.{},
    c_standard: CStandard = .gnu17,
    cpp_standard: CppStandard = .@"c++23",
};

/// For tests: a description of `targets` and `links`, built through a `StringTable` the way the
/// runtime builds one.
pub fn fromText(arena: std.mem.Allocator, targets: []const TextTarget, links: []const Link) !Description {
    var table: serialize.StringTable = .{};
    const records = try arena.alloc(Target, targets.len);
    for (records, targets) |*record, target| {
        record.* = .{
            .kind = target.kind,
            .name = try table.addString(arena, target.name),
            .sources = try table.addStringList(arena, target.sources),
            .includes = try table.addStringList(arena, target.includes),
            .public_includes = try table.addStringList(arena, target.public_includes),
            .c_standard = target.c_standard,
            .cpp_standard = target.cpp_standard,
        };
    }
    return .{ .string_bytes = table.bytes.items, .lists = table.lists.items, .targets = records, .links = links };
}

/// For tests: every target of `desc` with its text spelled out, so a whole target can be compared
/// at once.
pub fn toText(arena: std.mem.Allocator, desc: Description) ![]const TextTarget {
    const texts = try arena.alloc(TextTarget, desc.targets.len);
    for (texts, desc.targets) |*text, target| {
        text.* = .{
            .kind = target.kind,
            .name = target.name.slice(desc.string_bytes),
            .sources = try desc.strings(arena, target.sources),
            .includes = try desc.strings(arena, target.includes),
            .public_includes = try desc.strings(arena, target.public_includes),
            .c_standard = target.c_standard,
            .cpp_standard = target.cpp_standard,
        };
    }
    return texts;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "isValidName: letters, digits, _, - and ." {
    try testing.expect(isValidName("app"));
    try testing.expect(isValidName("Shapes2"));
    try testing.expect(isValidName("my_lib-v1.2"));
    try testing.expect(isValidName("a.")); // a dot is fine after the start
}

test "isValidName: names that would leave weld-out/" {
    try testing.expect(!isValidName("../foo"));
    try testing.expect(!isValidName("a/b"));
    try testing.expect(!isValidName("a\\b")); // Windows separator
    try testing.expect(!isValidName("."));
    try testing.expect(!isValidName(".."));
}

test "isValidName: a dot or a dash at the start is not allowed" {
    try testing.expect(!isValidName(".hidden"));
    try testing.expect(!isValidName("-app")); // looks like a flag
    try testing.expect(isValidName("a-")); // a dash is fine after the start
}

test "isValidName: everything else is not allowed" {
    try testing.expect(!isValidName("my project"));
    try testing.expect(!isValidName("c:app"));
    try testing.expect(!isValidName("zażółć")); // only ASCII letters
}

test "strings: a list's texts, in order, with repeats" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const desc: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{ "src/", "main.c", "src/" } }}, &.{});

    try testing.expectEqualDeep(@as([]const []const u8, &.{ "src/", "main.c", "src/" }), try desc.strings(arena.allocator(), desc.targets[0].sources));
}

test "fromText and toText: a description survives the trip through the table" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const targets = [_]TextTarget{
        .{ .name = "app", .sources = &.{"src/"}, .includes = &.{"include/"} },
        .{ .kind = .library, .name = "shapes", .sources = &.{"lib/"}, .public_includes = &.{"include/"}, .c_standard = .c11 },
    };
    const desc: Description = try fromText(arena.allocator(), &targets, &.{.{ .from = 0, .to = 1 }});

    try testing.expectEqualDeep(@as([]const TextTarget, &targets), try toText(arena.allocator(), desc));
    // "include/" is in both targets, but stored once.
    try testing.expectEqual(1, std.mem.count(u8, desc.string_bytes, "include/"));
}

test "check: a description built by the table passes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const desc: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }}, &.{});

    try desc.check();
}

test "check: text that doesn't end with a 0" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var desc: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }}, &.{});
    // Cut off the last 0: "app\0src/\0" becomes "app\0src/".
    desc.string_bytes = desc.string_bytes[0 .. desc.string_bytes.len - 1];

    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: a position outside its array" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // string_bytes: "app\0src/\0" (9 bytes). lists: sources [1, 4], includes [0], public_includes [0].
    const valid: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }}, &.{});
    var desc = valid;
    var targets = [1]Target{valid.targets[0]};
    var lists = [4]u32{ 1, 4, 0, 0 };
    desc.targets = &targets;
    desc.lists = &lists;
    try desc.check();

    // A name past the end of the text.
    targets[0].name = @fromBackingInt(9);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    // A list past the end of `lists`.
    targets[0].sources = @fromBackingInt(4);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    // A list longer than what's left of `lists`: 4 items, but only 3 numbers follow.
    lists[0] = 4;
    try testing.expectError(error.InvalidDescription, desc.check());
    lists[0] = 1;

    // A list item past the end of the text.
    lists[1] = 9;
    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: an enum value that doesn't exist" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const valid: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }}, &.{});
    var desc = valid;
    var targets = [1]Target{valid.targets[0]};
    desc.targets = &targets;

    // Written as bytes, the way a damaged file would hold them: Zig won't make such a value directly.
    const raw: *[7]u32 = @ptrCast(&targets[0]);

    raw[0] = 2; // kind: only 0 and 1 exist
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    raw[5] = 0; // c_standard: 0 means "not chosen" in build.h, but the runtime always picks one
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    raw[6] = 99; // cpp_standard
    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: a link to a target that doesn't exist" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const two_targets = [_]TextTarget{ .{ .sources = &.{"src/"} }, .{ .kind = .library, .name = "math", .sources = &.{"math/"} } };

    const valid: Description = try fromText(arena.allocator(), &two_targets, &.{.{ .from = 0, .to = 1 }});
    try valid.check();

    const bad_to: Description = try fromText(arena.allocator(), &two_targets, &.{.{ .from = 0, .to = 2 }});
    try testing.expectError(error.InvalidDescription, bad_to.check());

    const bad_from: Description = try fromText(arena.allocator(), &two_targets, &.{.{ .from = 2, .to = 1 }});
    try testing.expectError(error.InvalidDescription, bad_from.check());
}
