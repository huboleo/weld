//! What weld built last time, and from which files, so unchanged outputs are skipped.
//! Written and read with `serialize`.

const std = @import("std");
const serialize = @import("serialize");
const String = serialize.StringTable.String;
const List = serialize.StringTable.List;

const Manifest = @This();

/// The file's first 4 bytes, "wman" (weld manifest).
pub const magic: u32 = @bitCast(@as([4]u8, "wman".*));
pub const version: u32 = 1;

string_bytes: []const u8,
lists: []const u32,
files: []const File,
outputs: []const Output,

/// Reads a manifest written by serialize.write and checks its values.
pub fn read(arena: std.mem.Allocator, reader: *std.Io.Reader, size: u64) !Manifest {
    const manifest = try serialize.read(Manifest, arena, reader, size);
    try manifest.check();
    return manifest;
}

/// Checks the values of a manifest read from disk: `serialize.read` only checked the sizes.
/// After this, the rest of weld can use every position without checking it.
pub fn check(manifest: Manifest) error{InvalidManifest}!void {
    // Every string ends with a 0, so the last byte must be one. Without files there's no text.
    if (manifest.string_bytes.len > 0 and manifest.string_bytes[manifest.string_bytes.len - 1] != 0) {
        return error.InvalidManifest;
    }

    for (manifest.files) |file| {
        if (@backingInt(file.path) >= manifest.string_bytes.len) return error.InvalidManifest;
    }

    for (manifest.outputs) |output| {
        if (@backingInt(output.path) >= manifest.string_bytes.len) return error.InvalidManifest;

        const start = @backingInt(output.files);
        if (start >= manifest.lists.len) return error.InvalidManifest;
        // The length, then that many items, must fit in what's left after `start`.
        if (manifest.lists[start] > manifest.lists.len - start - 1) return error.InvalidManifest;

        // List items here are positions in `files`, not in `string_bytes`.
        for (output.files.slice(manifest.lists)) |position| {
            if (position >= manifest.files.len) return error.InvalidManifest;
        }
    }
}

/// Finds the files that changed since the manifest was written: bit i is set if files[i] did.
/// The files' paths are relative to `dir`. A file saved again with the same content gets its new
/// timestamp in `manifest.files`, so once that's written, the file doesn't have to be read again.
pub fn findChangedFiles(manifest: *Manifest, arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !std.DynamicBitSetUnmanaged {
    // Every file counts as changed until we know it's the same. A file that's missing or can't be
    // read stays changed: the rebuild will report what's wrong with it.
    var changed: std.DynamicBitSetUnmanaged = try .initFull(arena, manifest.files.len);

    const files = try arena.dupe(File, manifest.files);
    manifest.files = files;
    for (files, 0..) |*file, i| {
        const path = file.path.slice(manifest.string_bytes);
        const stat = dir.statFile(io, path, .{}) catch continue;
        if (stat.size != file.size) continue;

        // Only a file whose timestamp doesn't match, or can't be trusted (0), has to be read.
        const timestamp = changeTime(stat);
        if (file.timestamp == 0 or timestamp.nanoseconds != file.timestamp) {
            const stored = timestampToStore(io, timestamp);
            const hash = hashFile(io, dir, path) catch continue;
            if (hash != file.hash) continue;
            file.timestamp = stored;
        }

        changed.unset(i);
    }
    return changed;
}

/// Whether the output at `path` can be reused: it was built with the same inputs hash, and none of
/// its files changed. `changed` comes from `findChangedFiles`.
pub fn isUpToDate(manifest: Manifest, path: []const u8, inputs_hash: u64, changed: std.DynamicBitSetUnmanaged) bool {
    for (manifest.outputs) |output| {
        if (!std.mem.eql(u8, output.path.slice(manifest.string_bytes), path)) continue;

        if (output.inputs_hash != inputs_hash) return false;
        for (output.files.slice(manifest.lists)) |position| {
            if (changed.isSet(position)) return false;
        }
        return true;
    }
    // Not in the manifest, so it was never built.
    return false;
}

/// Writes the manifest to `path` inside `dir`.
pub fn write(manifest: Manifest, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    const file = try dir.createFile(io, path, .{});
    defer file.close(io);

    // No buffer: serialize.write already writes everything in one call.
    var file_writer = file.writer(io, &.{});
    serialize.write(Manifest, &file_writer.interface, manifest) catch return file_writer.err.?;
}

/// A file that some output was built from, as it looked last time.
pub const File = extern struct {
    size: u64,
    /// When the file was last changed, in nanoseconds. If it changed right before the manifest
    /// was written, we can't trust it, so we store 0 and the file gets hashed again next time.
    timestamp: i64,
    /// Hash of the file's content.
    hash: u64,
    path: String,
    /// Always 0. The struct takes 32 bytes, but the fields above use only 28, so this fills the gap.
    padding: u32 = 0,
};

/// Something weld built, like the build runner.
pub const Output = extern struct {
    /// Hash of everything that isn't a file: the compile command, the Zig version, the runtime.
    inputs_hash: u64,
    path: String,
    /// The files it was built from, as positions in `files`.
    files: List,
};

/// Collects the files weld builds from, to write them as a manifest.
pub const Builder = struct {
    table: serialize.StringTable = .{},
    files: std.ArrayList(File) = .empty,
    outputs: std.ArrayList(Output) = .empty,
    /// Where each path is in `files`, so a file is stored only once.
    positions: std.AutoHashMapUnmanaged(String, u32) = .empty,

    /// Adds a file and returns its position in `files`. `path` is relative to `dir`.
    pub fn addFile(builder: *Builder, arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !u32 {
        // The same path always gives the same String.
        const string = try builder.table.addString(arena, path);
        if (builder.positions.get(string)) |position| return position;

        // stat first: if the file is edited before it's hashed, the old timestamp
        // makes weld hash it again next time.
        const stat = try dir.statFile(io, path, .{});
        const timestamp = timestampToStore(io, changeTime(stat));
        const hash = try hashFile(io, dir, path);

        const position: u32 = @intCast(builder.files.items.len);
        try builder.files.append(arena, .{
            .size = stat.size,
            .timestamp = timestamp,
            .hash = hash,
            .path = string,
        });
        try builder.positions.put(arena, string, position);
        return position;
    }

    /// Adds an output. `files` are the positions `addFile` returned for the files it was built from.
    pub fn addOutput(builder: *Builder, arena: std.mem.Allocator, path: []const u8, inputs_hash: u64, files: []const u32) !void {
        try builder.outputs.append(arena, .{
            .inputs_hash = inputs_hash,
            .path = try builder.table.addString(arena, path),
            .files = try builder.table.addList(arena, files),
        });
    }

    /// Writes everything added so far as a manifest, to `path` inside `dir`.
    pub fn write(builder: *const Builder, io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
        const manifest: Manifest = .{
            .string_bytes = builder.table.bytes.items,
            .lists = builder.table.lists.items,
            .files = builder.files.items,
            .outputs = builder.outputs.items,
        };
        try manifest.write(io, dir, path);
    }
};

/// Replacing a file can preserve its mtime. Coarse timestamps can still hide quick edits.
pub fn changeTime(stat: std.Io.File.Stat) std.Io.Timestamp {
    return .fromNanoseconds(@max(stat.mtime.nanoseconds, stat.ctime.nanoseconds));
}

/// Store 0 for an unreliable timestamp so the file is hashed again next time.
/// Call this before hashing the file.
fn timestampToStore(io: std.Io, timestamp: std.Io.Timestamp) i64 {
    // Some file systems store times in steps of up to 2 seconds. A file this new could be
    // edited again and keep the same timestamp.
    const age = timestamp.durationTo(std.Io.Clock.real.now(io));
    if (age.nanoseconds < 2 * std.time.ns_per_s) return 0;
    // Also 0 for a date too far away for an i64.
    return std.math.cast(i64, timestamp.nanoseconds) orelse 0;
}

/// Hashes a command, for an output's `inputs_hash`. Zig's version and the runtime's hash are part
/// of the paths in weld's commands, so a change in either gives another hash too.
pub fn hashCommand(argv: []const []const u8) u64 {
    var hasher: std.hash.XxHash64 = .init(0);
    for (argv) |arg| {
        // The length first, so "ab" "c" and "a" "bc" give different hashes.
        hasher.update(std.mem.asBytes(&arg.len));
        hasher.update(arg);
    }
    return hasher.final();
}

/// Hashes a file's content using XxHash64. Reads file in 16KB chunks.
fn hashFile(io: std.Io, dir: std.Io.Dir, path: []const u8) !u64 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);

    var buffer: [16 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &.{});
    var hasher: std.hash.XxHash64 = .init(0);

    while (true) {
        const bytes_read = file_reader.interface.readSliceShort(&buffer) catch return file_reader.err.?;
        hasher.update(buffer[0..bytes_read]);
        if (bytes_read < buffer.len) {
            return hasher.final();
        }
    }
}

/// A valid manifest for tests: build-runner, built from build.c and util.h.
/// string_bytes: "build.c\0util.h\0build-runner\0" (28 bytes). lists: [2, 0, 1].
const test_manifest: Manifest = .{
    .string_bytes = "build.c\x00util.h\x00build-runner\x00",
    .lists = &.{ 2, 0, 1 },
    .files = &.{
        .{ .size = 812, .timestamp = 1, .hash = 2, .path = @fromBackingInt(0) },
        .{ .size = 230, .timestamp = 3, .hash = 4, .path = @fromBackingInt(8) },
    },
    .outputs = &.{.{ .inputs_hash = 5, .path = @fromBackingInt(15), .files = @fromBackingInt(0) }},
};

test "check: a valid manifest passes" {
    try test_manifest.check();
}

test "check: an empty manifest passes" {
    const empty: Manifest = .{ .string_bytes = "", .lists = &.{}, .files = &.{}, .outputs = &.{} };
    try empty.check();
}

test "check: text that doesn't end with a 0" {
    var manifest = test_manifest;
    manifest.string_bytes = manifest.string_bytes[0 .. manifest.string_bytes.len - 1];

    try std.testing.expectError(error.InvalidManifest, manifest.check());
}

test "check: a position outside its array" {
    // Copies the manifest can point to, so each case can change one value.
    var files = test_manifest.files[0..2].*;
    var outputs = test_manifest.outputs[0..1].*;
    var lists = test_manifest.lists[0..3].*;
    var manifest = test_manifest;
    manifest.files = &files;
    manifest.outputs = &outputs;
    manifest.lists = &lists;
    try manifest.check();

    // A file's path past the end of the text.
    files[0].path = @fromBackingInt(28);
    try std.testing.expectError(error.InvalidManifest, manifest.check());
    files[0] = test_manifest.files[0];

    // An output's path past the end of the text.
    outputs[0].path = @fromBackingInt(28);
    try std.testing.expectError(error.InvalidManifest, manifest.check());
    outputs[0] = test_manifest.outputs[0];

    // A list past the end of `lists`.
    outputs[0].files = @fromBackingInt(3);
    try std.testing.expectError(error.InvalidManifest, manifest.check());
    outputs[0] = test_manifest.outputs[0];

    // A list longer than what's left of `lists`: 3 items, but only 2 numbers follow.
    lists[0] = 3;
    try std.testing.expectError(error.InvalidManifest, manifest.check());
    lists[0] = 2;

    // A list item past the end of `files`: only 0 and 1 exist.
    lists[2] = 2;
    try std.testing.expectError(error.InvalidManifest, manifest.check());
}

test "read: reads back what serialize.write wrote" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try serialize.write(Manifest, &writer, test_manifest);

    var reader: std.Io.Reader = .fixed(writer.buffered());
    try std.testing.expectEqualDeep(test_manifest, try read(arena.allocator(), &reader, writer.buffered().len));
}

test "read: a manifest with a position outside its array is rejected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var outputs = test_manifest.outputs[0..1].*;
    outputs[0].path = @fromBackingInt(28);
    var manifest = test_manifest;
    manifest.outputs = &outputs;
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try serialize.write(Manifest, &writer, manifest);

    var reader: std.Io.Reader = .fixed(writer.buffered());
    try std.testing.expectError(error.InvalidManifest, read(arena.allocator(), &reader, writer.buffered().len));
}

test "hashFile: gives the same hash as hashing all the bytes at once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Every chunk has different bytes, so a skipped or repeated chunk changes the hash.
    const chunk_size = 16 * 1024;
    var data: [2 * chunk_size + 1]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i / chunk_size + i);

    // Empty, less than a chunk, and sizes around the end of a chunk.
    for ([_]usize{ 0, 5, chunk_size - 1, chunk_size, chunk_size + 1, 2 * chunk_size, data.len }) |size| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = data[0..size] });

        const expected = std.hash.XxHash64.hash(0, data[0..size]);
        try std.testing.expectEqual(expected, try hashFile(std.testing.io, tmp.dir, "file"));
    }
}

test "hashFile: only the content matters, not the name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.h", .data = "int x = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "same.h", .data = "int x = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "changed.h", .data = "int x = 2;" });

    const hash = try hashFile(std.testing.io, tmp.dir, "a.h");
    try std.testing.expectEqual(hash, try hashFile(std.testing.io, tmp.dir, "same.h"));
    try std.testing.expect(hash != try hashFile(std.testing.io, tmp.dir, "changed.h"));
}

test "hashFile: a missing file is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.FileNotFound, hashFile(std.testing.io, tmp.dir, "missing.h"));
}

test "hashCommand: any difference gives another hash" {
    const hash = hashCommand(&.{ "zig", "cc", "ab", "c" });
    try std.testing.expectEqual(hash, hashCommand(&.{ "zig", "cc", "ab", "c" }));

    try std.testing.expect(hash != hashCommand(&.{ "zig", "c++", "ab", "c" }));
    try std.testing.expect(hash != hashCommand(&.{ "zig", "cc", "c", "ab" }));
    // The same letters, split differently.
    try std.testing.expect(hash != hashCommand(&.{ "zig", "cc", "a", "bc" }));
}

test "addFile: the same path is stored once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.c", .data = "int x = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "util.h", .data = "int y;" });

    var builder: Builder = .{};
    try std.testing.expectEqual(0, try builder.addFile(arena.allocator(), std.testing.io, tmp.dir, "build.c"));
    try std.testing.expectEqual(1, try builder.addFile(arena.allocator(), std.testing.io, tmp.dir, "util.h"));
    try std.testing.expectEqual(0, try builder.addFile(arena.allocator(), std.testing.io, tmp.dir, "build.c"));
    try std.testing.expectEqual(2, builder.files.items.len);
}

// Make freshly written files old enough to trust without sleeping.
fn laterIo(vtable: *std.Io.VTable) std.Io {
    var io = std.testing.io;
    vtable.* = io.vtable.*;
    vtable.now = struct {
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const time = clock.now(std.testing.io);
            return if (clock == .real) time.addDuration(.fromSeconds(10)) else time;
        }
    }.now;
    io.vtable = vtable;
    return io;
}

test "addFile: stores the file's size, timestamp, hash and path" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.c", .data = "int x = 1;" });
    const old: std.Io.Timestamp = .fromNanoseconds(1_000_000_000 * std.time.ns_per_s);
    try tmp.dir.setTimestamps(std.testing.io, "build.c", .{ .modify_timestamp = .{ .new = old } });
    const stat = try tmp.dir.statFile(std.testing.io, "build.c", .{});

    var vtable: std.Io.VTable = undefined;
    var builder: Builder = .{};
    _ = try builder.addFile(arena.allocator(), laterIo(&vtable), tmp.dir, "build.c");

    const file = builder.files.items[0];
    try std.testing.expectEqual(10, file.size);
    try std.testing.expectEqual(stat.ctime.nanoseconds, file.timestamp);
    try std.testing.expectEqual(std.hash.XxHash64.hash(0, "int x = 1;"), file.hash);
    try std.testing.expectEqualStrings("build.c", file.path.slice(builder.table.bytes.items));
}

test "addFile: a file changed just now gets timestamp 0" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.c", .data = "int x = 1;" });

    var builder: Builder = .{};
    _ = try builder.addFile(arena.allocator(), std.testing.io, tmp.dir, "build.c");

    try std.testing.expectEqual(0, builder.files.items[0].timestamp);
}

test "addOutput: stores each output's path, inputs hash and files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // Two object files that share a header, at position 2.
    var builder: Builder = .{};
    try builder.addOutput(arena.allocator(), "main.o", 5, &.{ 0, 2 });
    try builder.addOutput(arena.allocator(), "util.o", 6, &.{ 1, 2 });

    const main = builder.outputs.items[0];
    try std.testing.expectEqualStrings("main.o", main.path.slice(builder.table.bytes.items));
    try std.testing.expectEqual(5, main.inputs_hash);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, main.files.slice(builder.table.lists.items));

    const util = builder.outputs.items[1];
    try std.testing.expectEqualStrings("util.o", util.path.slice(builder.table.bytes.items));
    try std.testing.expectEqual(6, util.inputs_hash);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, util.files.slice(builder.table.lists.items));
}

test "write: read gives back what the builder collected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.c", .data = "int x = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "util.h", .data = "int y;" });

    var builder: Builder = .{};
    const build_c = try builder.addFile(arena.allocator(), std.testing.io, tmp.dir, "build.c");
    const util_h = try builder.addFile(arena.allocator(), std.testing.io, tmp.dir, "util.h");
    try builder.addOutput(arena.allocator(), "build-runner", 5, &.{ build_c, util_h });
    try builder.write(std.testing.io, tmp.dir, "manifest");

    const file = try tmp.dir.openFile(std.testing.io, "manifest", .{});
    defer file.close(std.testing.io);
    var file_reader = file.reader(std.testing.io, &.{});
    const manifest = try read(arena.allocator(), &file_reader.interface, try file_reader.getSize());

    try std.testing.expectEqualSlices(File, builder.files.items, manifest.files);
    const output = manifest.outputs[0];
    try std.testing.expectEqualStrings("build-runner", output.path.slice(manifest.string_bytes));
    try std.testing.expectEqual(5, output.inputs_hash);
    try std.testing.expectEqualSlices(u32, &.{ build_c, util_h }, output.files.slice(manifest.lists));
}

test "findChangedFiles: only files with different content, or missing ones" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var builder: Builder = .{};
    var vtable: std.Io.VTable = undefined;
    for ([_][]const u8{ "same.h", "touched.h", "edited.h", "longer.h", "deleted.h", "recent.h" }) |path| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "int x = 1;" });
        // Only same.h has a trusted timestamp. The others may change within one clock tick.
        const io = if (std.mem.eql(u8, path, "same.h")) laterIo(&vtable) else std.testing.io;
        _ = try builder.addFile(arena.allocator(), io, tmp.dir, path);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "touched.h", .data = "int x = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "edited.h", .data = "int x = 2;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "longer.h", .data = "int x = 100;" });
    try tmp.dir.deleteFile(std.testing.io, "deleted.h");

    var manifest: Manifest = .{
        .string_bytes = builder.table.bytes.items,
        .lists = builder.table.lists.items,
        .files = builder.files.items,
        .outputs = builder.outputs.items,
    };
    const changed = try manifest.findChangedFiles(arena.allocator(), std.testing.io, tmp.dir);
    for ([_]bool{ false, false, true, true, true, false }, 0..) |expected, i| {
        try std.testing.expectEqual(expected, changed.isSet(i));
    }
}

test "findChangedFiles: a file with the same size and timestamp isn't read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "util.h", .data = "int x = 1;" });
    const stat = try tmp.dir.statFile(std.testing.io, "util.h", .{});
    const timestamp: i64 = @intCast(changeTime(stat).nanoseconds);

    // The stored hash is wrong, so reading the file would mark it as changed.
    var manifest: Manifest = .{
        .string_bytes = "util.h\x00",
        .lists = &.{},
        .files = &.{.{ .size = 10, .timestamp = timestamp, .hash = 0, .path = @fromBackingInt(0) }},
        .outputs = &.{},
    };
    const changed = try manifest.findChangedFiles(arena.allocator(), std.testing.io, tmp.dir);
    try std.testing.expect(!changed.isSet(0));
}

test "findChangedFiles: replacing a file can preserve its size and mtime" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const mtime = 1_000_000_000 * std.time.ns_per_s;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "util.h", .data = "int x = 1;" });
    try tmp.dir.setTimestamps(std.testing.io, "util.h", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = mtime } } });

    const stat = try tmp.dir.statFile(std.testing.io, "util.h", .{});
    try std.testing.expect(stat.ctime.nanoseconds > mtime);

    // With the old mtime preserved, a new ctime should trigger a hash check.
    var vtable: std.Io.VTable = undefined;
    const io = laterIo(&vtable);
    for ([_][]const u8{ "int x = 1;", "int x = 2;" }, [_]bool{ false, true }) |previous, expected| {
        const hash = std.hash.XxHash64.hash(0, previous);
        var manifest: Manifest = .{
            .string_bytes = "util.h\x00",
            .lists = &.{},
            .files = &.{.{ .size = 10, .timestamp = mtime, .hash = hash, .path = @fromBackingInt(0) }},
            .outputs = &.{},
        };
        const changed = try manifest.findChangedFiles(arena.allocator(), io, tmp.dir);
        try std.testing.expectEqual(expected, changed.isSet(0));
        if (!expected) try std.testing.expectEqual(stat.ctime.nanoseconds, manifest.files[0].timestamp);
    }
}

test "isUpToDate: the same inputs hash and no changed files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // files: main.c (0), util.c (1), util.h (2), which both outputs use.
    var builder: Builder = .{};
    try builder.addOutput(arena.allocator(), "main.o", 5, &.{ 0, 2 });
    try builder.addOutput(arena.allocator(), "util.o", 6, &.{ 1, 2 });
    const manifest: Manifest = .{
        .string_bytes = builder.table.bytes.items,
        .lists = builder.table.lists.items,
        .files = &.{},
        .outputs = builder.outputs.items,
    };
    var changed: std.DynamicBitSetUnmanaged = try .initEmpty(arena.allocator(), 3);

    // Nothing changed.
    try std.testing.expect(manifest.isUpToDate("main.o", 5, changed));
    try std.testing.expect(manifest.isUpToDate("util.o", 6, changed));

    // Another inputs hash, and an output that was never built.
    try std.testing.expect(!manifest.isUpToDate("main.o", 99, changed));
    try std.testing.expect(!manifest.isUpToDate("new.o", 5, changed));

    // util.c is only used by util.o.
    changed.set(1);
    try std.testing.expect(manifest.isUpToDate("main.o", 5, changed));
    try std.testing.expect(!manifest.isUpToDate("util.o", 6, changed));

    // util.h is used by both.
    changed.unset(1);
    changed.set(2);
    try std.testing.expect(!manifest.isUpToDate("main.o", 5, changed));
    try std.testing.expect(!manifest.isUpToDate("util.o", 6, changed));
}
