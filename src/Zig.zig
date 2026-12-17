//! A Zig version inside weld's home: which release it is, and where its files are.

const std = @import("std");
const builtin = @import("builtin");
const test_zig = @import("test_zig");
const Home = @import("Home.zig");

const Zig = @This();

/// Which Zig this is, and where it's downloaded from.
release: Release,
/// This version's folder: <home>/zig/<version>.
dir: []const u8,
/// Its executable, inside dir.
exe: []const u8,
/// Its lib folder (libc and libc++ headers, among others), inside dir. Zig's dry run prints
/// header paths inside it.
lib_dir: []const u8,

/// A Zig release: its version, and the tarball for this OS with its checksum.
pub const Release = struct {
    version: []const u8,
    tarball: []const u8,
    shasum: []const u8,
};

/// The shape of zig-releases.zon.
const ReleasesFile = struct {
    default: []const u8,
    releases: []const struct {
        version: []const u8,
        platforms: []const struct {
            name: []const u8,
            tarball: []const u8,
            shasum: []const u8,
        },
    },
};

/// The Zig versions weld supports, written by `zig build update-zig-releases`.
const releases_file: ReleasesFile = @import("zig-releases.zon");

/// The platform weld is compiled for, named like in zig-releases.zon, e.g. "aarch64-macos".
const platform = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag);

/// The target for the build runner and clangd's host flags, e.g. "aarch64-macos-none".
pub const host_target = platform ++ "-" ++ @tagName(builtin.abi);

/// The release weld installs when a project doesn't choose one.
pub const default_release: Release = findRelease(releases_file.default).?;

/// The versions weld supports, for messages: "0.17.1" or "0.16.0, 0.17.1".
pub const supported_versions: []const u8 = blk: {
    var list: []const u8 = "";
    for (releases_file.releases, 0..) |release, i| {
        if (i > 0) list = list ++ ", ";
        list = list ++ release.version;
    }
    break :blk list;
};

/// The release of `version` for this platform, or null when weld doesn't support it.
pub fn findRelease(version: []const u8) ?Release {
    for (releases_file.releases) |release| {
        if (!std.mem.eql(u8, release.version, version)) continue;

        for (release.platforms) |p| {
            if (std.mem.eql(u8, p.name, platform)) {
                return .{ .version = release.version, .tarball = p.tarball, .shasum = p.shasum };
            }
        }
    }
    return null;
}

/// The folder inside weld's home that holds every installed Zig version.
const dir_name = "zig";
const exe_name = if (builtin.os.tag == .windows) "zig.exe" else "zig";
const sep = std.fs.path.sep_str;

/// Where `release` lives inside `home`. It only joins paths: installing is up to
/// tooling.ensureZigIsInstalled.
pub fn init(arena: std.mem.Allocator, home: Home, release: Release) !Zig {
    const dir = try std.fs.path.join(arena, &.{ home.dir, dir_name, release.version });
    return .{
        .release = release,
        .dir = dir,
        .exe = try std.fs.path.join(arena, &.{ dir, exe_name }),
        .lib_dir = try std.fs.path.join(arena, &.{ dir, "lib" }),
    };
}

const fake_dir = Home.for_tests.dir ++ sep ++ dir_name ++ sep ++ default_release.version;

/// The default Zig inside Home.for_tests, for tests that write fake files at its paths.
pub const fake_for_tests: Zig = .{
    .release = default_release,
    .dir = fake_dir,
    .exe = fake_dir ++ sep ++ exe_name,
    .lib_dir = fake_dir ++ sep ++ "lib",
};

/// The Zig running `zig build test`, for tests that really compile something. Never for tests
/// that write files at its paths. Its release isn't checked against the real version: tests
/// that use it never download anything.
pub const real_for_tests: Zig = .{
    .release = default_release,
    .dir = std.fs.path.dirname(test_zig.zig_exe).?,
    .exe = test_zig.zig_exe,
    .lib_dir = test_zig.zig_lib_dir,
};

test "init: the same paths as fake_for_tests" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const zig = try init(arena.allocator(), Home.for_tests, default_release);
    try std.testing.expectEqualDeep(fake_for_tests, zig);
}

test "findRelease: the default version, and null for one weld doesn't support" {
    const release = findRelease(releases_file.default).?;
    try std.testing.expectEqualStrings(releases_file.default, release.version);
    try std.testing.expect(std.mem.indexOf(u8, release.tarball, platform) != null);
    try std.testing.expectEqual(null, findRelease("0.0.0"));
}

test "real_for_tests: a real Zig and its lib folder" {
    try std.Io.Dir.cwd().access(std.testing.io, real_for_tests.exe, .{});
    try std.Io.Dir.cwd().access(std.testing.io, real_for_tests.lib_dir ++ sep ++ "std" ++ sep ++ "std.zig", .{});
}
