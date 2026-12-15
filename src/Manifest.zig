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

/// A file that some output was built from, as it looked last time.
pub const File = extern struct {
    size: u64,
    /// When the file was last changed, in nanoseconds. If it changed right before the manifest
    /// was written, we can't trust it, so we store 0 and the file gets hashed again next time.
    mtime: i64,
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

/// Hashes a file's content using XxHash3. Reads file in 16KB chunks.
fn hashFile(io: std.Io, dir: std.Io.Dir, path: []const u8) !u64 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);

    var buffer: [16 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &.{});
    var hasher: std.hash.XxHash3 = .init(0);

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
        .{ .size = 812, .mtime = 1, .hash = 2, .path = @fromBackingInt(0) },
        .{ .size = 230, .mtime = 3, .hash = 4, .path = @fromBackingInt(8) },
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

        const expected = std.hash.XxHash3.hash(0, data[0..size]);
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
