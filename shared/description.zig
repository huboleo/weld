//! The build description: what a build script declares. The runtime writes it with `serialize`,
//! and weld reads it back. Used by runtime/ and src/.

const std = @import("std");
const serialize = @import("serialize");
const String = serialize.StringTable.String;
const List = serialize.StringTable.List;

pub const Platform = @import("Platform.zig");

pub const Description = struct {
    /// The file's first 4 bytes, "wdsc" (weld description).
    pub const magic: u32 = @bitCast(@as([4]u8, "wdsc".*));
    /// Stays at 1 until release. A new runtime invalidates the cached description.
    pub const version: u32 = 1;

    string_bytes: []const u8,
    lists: []const u32,
    targets: []const Target,
    profiles: []const Profile = &.{},
    default_profile: ?u32 = null,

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
        // Every string ends with a 0, so the last byte must be one.
        if (desc.string_bytes.len > 0 and desc.string_bytes[desc.string_bytes.len - 1] != 0) {
            return error.InvalidDescription;
        }

        if (desc.default_profile) |index| {
            if (index >= desc.profiles.len) return error.InvalidDescription;
        }
        for (desc.profiles, 0..) |profile, i| {
            try desc.checkName(profile.name, desc.profiles[0..i]);
            try desc.checkFlags(profile.compiler_flags);
            if (std.enums.fromInt(Optimization, @backingInt(profile.optimization)) == null) return error.InvalidDescription;
        }

        for (desc.targets, 0..) |target, i| {
            try desc.checkName(target.name, desc.targets[0..i]);
            if (@backingInt(target.output_path) >= desc.string_bytes.len) return error.InvalidDescription;
            const output_path = target.output_path.slice(desc.string_bytes);
            if (output_path.len != 0 and !isValidOutputPath(output_path)) return error.InvalidDescription;

            for ([_]List{ target.sources, target.includes, target.public_includes }) |paths| {
                try desc.checkList(paths, desc.string_bytes.len);
                for (paths.slice(desc.lists)) |pos| {
                    const path: String = @fromBackingInt(pos);
                    if (std.mem.findScalar(u8, path.slice(desc.string_bytes), '\\') != null) return error.InvalidDescription;
                }
            }
            try desc.checkList(target.libraries, desc.targets.len);
            try desc.checkFlags(target.compiler_flags);

            // Only the values an enum lists: a `switch` on any other is undefined behavior.
            if (std.enums.fromInt(Target.Kind, @backingInt(target.kind)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(CStandard, @backingInt(target.c_standard)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(CppStandard, @backingInt(target.cpp_standard)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(Arch, @backingInt(target.target.arch)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(Os, @backingInt(target.target.os)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(Abi, @backingInt(target.target.abi)) == null) return error.InvalidDescription;
            if (std.enums.fromInt(Optimization, @backingInt(target.optimization)) == null) return error.InvalidDescription;
            if (!target.target.isComplete()) return error.InvalidDescription;
        }
    }

    fn checkName(desc: Description, key: String, earlier: anytype) error{InvalidDescription}!void {
        if (@backingInt(key) >= desc.string_bytes.len) return error.InvalidDescription;
        const name = key.slice(desc.string_bytes);
        if (name.len == 0 or !isValidName(name)) return error.InvalidDescription;
        for (earlier) |previous| {
            if (std.ascii.eqlIgnoreCase(previous.name.slice(desc.string_bytes), name)) return error.InvalidDescription;
        }
    }

    fn checkFlags(desc: Description, flags: List) error{InvalidDescription}!void {
        try desc.checkList(flags, desc.string_bytes.len);
        for (flags.slice(desc.lists)) |pos| {
            if (desc.string_bytes[pos] == 0) return error.InvalidDescription;
        }
    }

    fn checkList(desc: Description, list: List, limit: usize) error{InvalidDescription}!void {
        const start = @backingInt(list);
        if (start >= desc.lists.len) return error.InvalidDescription;
        // The length and all the items must fit in the table.
        if (desc.lists[start] > desc.lists.len - start - 1) return error.InvalidDescription;
        for (list.slice(desc.lists)) |position| {
            if (position >= limit) return error.InvalidDescription;
        }
    }
};

pub const Target = extern struct {
    kind: Kind,
    name: String,
    sources: List,
    includes: List,
    public_includes: List,
    /// Direct library indices in declaration order.
    libraries: List,
    c_standard: CStandard,
    cpp_standard: CppStandard,
    target: TargetTriple,
    optimization: Optimization,
    compiler_flags: List,
    output_path: String,

    pub const Kind = enum(u32) { executable, library };
};

// Keep omitted settings distinct from explicit "none" and -O0 until resolution.
pub const Arch = enum(c_uint) { unset, x86_64, x86, aarch64, arm };
pub const Os = enum(c_uint) { unset, windows, macos, linux };
pub const Abi = enum(c_uint) { unset, none, gnu, musl, msvc, gnueabi, gnueabihf, musleabi, musleabihf };
pub const Optimization = enum(c_uint) { unset, O0, O1, O2, O3, Og, Os, Oz };

pub const TargetTriple = extern struct {
    arch: Arch = .unset,
    os: Os = .unset,
    abi: Abi = .unset,

    pub fn isComplete(triple: TargetTriple) bool {
        if (triple.arch == .unset) return triple.os == .unset and triple.abi == .unset;
        return triple.os != .unset;
    }
};

pub const Profile = extern struct {
    name: String,
    optimization: Optimization,
    compiler_flags: List,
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

/// Reject drive prefixes and traversal on every host, including in cached descriptions.
pub fn isValidOutputPath(path: []const u8) bool {
    if (std.mem.findAny(u8, path, ":\\") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// For tests: a target with its text instead of positions, so tests can write targets directly.
/// The defaults are an executable named "app" with the runtime's default standards.
pub const TextTarget = struct {
    kind: Target.Kind = .executable,
    name: []const u8 = "app",
    sources: []const []const u8 = &.{},
    includes: []const []const u8 = &.{},
    public_includes: []const []const u8 = &.{},
    libraries: []const u32 = &.{},
    c_standard: CStandard = .gnu17,
    cpp_standard: CppStandard = .@"c++23",
    target: TargetTriple = .{},
    optimization: Optimization = .unset,
    compiler_flags: []const []const u8 = &.{},
    output_path: []const u8 = "",
};

/// Builds a test description through the same StringTable as the runtime.
pub fn fromText(arena: std.mem.Allocator, targets: []const TextTarget) !Description {
    var table: serialize.StringTable = .{};
    const records = try arena.alloc(Target, targets.len);
    for (records, targets) |*record, target| {
        record.* = .{
            .kind = target.kind,
            .name = try table.addString(arena, target.name),
            .sources = try table.addStringList(arena, target.sources),
            .includes = try table.addStringList(arena, target.includes),
            .public_includes = try table.addStringList(arena, target.public_includes),
            .libraries = try table.addList(arena, target.libraries),
            .c_standard = target.c_standard,
            .cpp_standard = target.cpp_standard,
            .target = target.target,
            .optimization = target.optimization,
            .compiler_flags = try table.addStringList(arena, target.compiler_flags),
            .output_path = try table.addString(arena, target.output_path),
        };
    }
    return .{ .string_bytes = table.bytes.items, .lists = table.lists.items, .targets = records };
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
            .libraries = target.libraries.slice(desc.lists),
            .c_standard = target.c_standard,
            .cpp_standard = target.cpp_standard,
            .target = target.target,
            .optimization = target.optimization,
            .compiler_flags = try desc.strings(arena, target.compiler_flags),
            .output_path = target.output_path.slice(desc.string_bytes),
        };
    }
    return texts;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test {
    _ = Platform;
}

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
    const desc: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{ "src/", "main.c", "src/" } }});

    try testing.expectEqualDeep(@as([]const []const u8, &.{ "src/", "main.c", "src/" }), try desc.strings(arena.allocator(), desc.targets[0].sources));
}

test "fromText and toText: a description survives the trip through the table" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const targets = [_]TextTarget{
        .{
            .name = "app",
            .output_path = "linux/app",
            .libraries = &.{1},
            .sources = &.{"src/"},
            .includes = &.{"include/"},
            .target = .{ .arch = .aarch64, .os = .macos, .abi = .none },
            .optimization = .O0,
            .compiler_flags = &.{ "-Wall", "-DNAME=a b" },
        },
        .{ .kind = .library, .name = "shapes", .sources = &.{"lib/"}, .public_includes = &.{"include/"}, .c_standard = .c11 },
    };
    const desc: Description = try fromText(arena.allocator(), &targets);
    try desc.check();

    try testing.expectEqualDeep(@as([]const TextTarget, &targets), try toText(arena.allocator(), desc));
    // "include/" is in both targets, but stored once.
    try testing.expectEqual(1, std.mem.count(u8, desc.string_bytes, "include/"));
}

test "check: a description built by the table passes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const desc: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }});

    try desc.check();
}

test "check: text that doesn't end with a 0" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var desc: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }});
    // Cut off the last 0: "app\0src/\0" becomes "app\0src/".
    desc.string_bytes = desc.string_bytes[0 .. desc.string_bytes.len - 1];

    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: a position outside its array" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // string_bytes: "app\0src/\0\0" (10 bytes). lists: sources [1, 4], includes [0], public_includes [0], libraries [0], compiler_flags [0].
    const valid: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }});
    var desc = valid;
    var targets = [1]Target{valid.targets[0]};
    var lists = [_]u32{ 1, 4, 0, 0, 0, 0 };
    desc.targets = &targets;
    desc.lists = &lists;
    try desc.check();

    // A missing library list or a list that runs past the end.
    targets[0].libraries = @fromBackingInt(lists.len);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];
    lists[4] = 2;
    try testing.expectError(error.InvalidDescription, desc.check());
    lists[4] = 0;

    targets[0].compiler_flags = @fromBackingInt(lists.len);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    const past_end: u32 = @intCast(desc.string_bytes.len);
    targets[0].name = @fromBackingInt(past_end);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    targets[0].output_path = @fromBackingInt(past_end);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    // A list past the end of `lists`.
    targets[0].sources = @fromBackingInt(lists.len);
    try testing.expectError(error.InvalidDescription, desc.check());
    targets[0] = valid.targets[0];

    // A list longer than what's left of `lists`: 6 items, but only 5 numbers follow.
    lists[0] = 6;
    try testing.expectError(error.InvalidDescription, desc.check());
    lists[0] = 1;

    // A list item past the end of the text.
    lists[1] = past_end;
    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: an enum value that doesn't exist" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const valid: Description = try fromText(arena.allocator(), &.{.{ .sources = &.{"src/"} }});
    var desc = valid;
    var targets = [1]Target{valid.targets[0]};
    desc.targets = &targets;

    // Written as bytes, the way a damaged file would hold them: Zig won't make such a value directly.
    const t = &targets[0];
    inline for (.{ &t.kind, &t.c_standard, &t.cpp_standard, &t.target.arch, &t.target.os, &t.target.abi, &t.optimization }) |field| {
        const raw: *u32 = @ptrCast(field);
        raw.* = 99;
        try testing.expectError(error.InvalidDescription, desc.check());
        t.* = valid.targets[0];
    }
    const standard: *u32 = @ptrCast(&t.c_standard);
    standard.* = 0; // The runtime always picks a C standard.
    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: invalid target name, output path, platform or compiler argument" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]TextTarget{
        .{ .name = "" },
        .{ .name = "../app" },
        .{ .sources = &.{"!src\\old"} },
        .{ .includes = &.{"src\\include"} },
        .{ .public_includes = &.{"lib\\include"} },
        .{ .output_path = "tools\\app" },
        .{ .output_path = "/app" },
        .{ .output_path = "C:\\app" },
        .{ .output_path = "linux/../app" },
        .{ .output_path = "linux\\..\\app" },
        .{ .output_path = "linux/" },
        .{ .target = .{ .arch = .arm } },
        .{ .target = .{ .abi = .gnu } },
        .{ .compiler_flags = &.{ "-Wall", "" } },
    }) |target| {
        const desc = try fromText(arena.allocator(), &.{target});
        try testing.expectError(error.InvalidDescription, desc.check());
    }
}

test "check: a link to a target that doesn't exist" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const desc = try fromText(arena.allocator(), &.{.{ .libraries = &.{1} }});
    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: target names are unique across kinds and output paths, ignoring case" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const desc = try fromText(arena.allocator(), &.{
        .{ .name = "app" },
        .{ .name = "APP", .kind = .library, .output_path = "other" },
    });
    try testing.expectError(error.InvalidDescription, desc.check());
}

test "check: profile names, settings and the default index" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var table: serialize.StringTable = .{};
    const debug: Profile = .{
        .name = try table.addString(alloc, "debug"),
        .optimization = .O0,
        .compiler_flags = try table.addStringList(alloc, &.{"-Wall"}),
    };
    var profiles = [_]Profile{ debug, debug };
    profiles[1].name = try table.addString(alloc, "DEBUG");
    const bad_flags = try table.addStringList(alloc, &.{""});
    var desc: Description = .{ .string_bytes = table.bytes.items, .lists = table.lists.items, .targets = &.{} };
    desc.default_profile = 0;
    try testing.expectError(error.InvalidDescription, desc.check());
    desc.profiles = &profiles;
    try testing.expectError(error.InvalidDescription, desc.check());
    desc.profiles = profiles[0..1];
    try desc.check();
    profiles[0].compiler_flags = bad_flags;
    try testing.expectError(error.InvalidDescription, desc.check());
    profiles[0] = debug;
    const raw: *u32 = @ptrCast(&profiles[0].optimization);
    raw.* = 99;
    try testing.expectError(error.InvalidDescription, desc.check());
}
