//! Writes a file only if its new content differs from what's on disk. The content is pushed in
//! chunks and compared with the old file as it comes; the first difference starts a tmp file,
//! which replaces the old file at `finish`. Same content: nothing is written, the mtime stays.
const std = @import("std");
const Io = std.Io;

const FileUpdate = @This();

io: Io,
/// Where the file is. The tmp file is created in `dir` too, so the rename stays in one folder.
dir: Io.Dir,
/// Must stay valid until `finish`.
sub_path: []const u8,
/// The file on disk, read while comparing. Null when there's none: then everything is written.
old: ?Io.File.Reader,
/// How many bytes of the old file equal the content pushed so far. At the first difference,
/// that many bytes are copied from the old file into the tmp file.
matched: u64 = 0,
/// The tmp file, created at the first difference. Still null at the end: nothing changed.
new: ?Io.File.Atomic = null,
/// Writes into `new`. It tracks its own position, so the copied prefix and the chunks after it
/// land one after another. Set together with `new`.
writer: Io.File.Writer = undefined,
write_buffer: [64 * 1024]u8 = undefined,

/// `buffer` is for reading the old file.
pub fn init(io: Io, dir: Io.Dir, sub_path: []const u8, buffer: []u8) !FileUpdate {
    const old_file = dir.openFile(io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .io = io, .dir = dir, .sub_path = sub_path, .old = null },
        else => return err,
    };

    return .{ .io = io, .dir = dir, .sub_path = sub_path, .old = old_file.reader(io, buffer) };
}

pub fn deinit(file_update: *FileUpdate) void {
    if (file_update.old) |*old| old.file.close(file_update.io);
    // Deletes the tmp file if `finish` never put it in place, e.g. after an error.
    if (file_update.new) |*new| new.deinit(file_update.io);
}

/// Takes the next part of the new content. While it matches the old file, it's only compared;
/// from the first difference on, it's written into the tmp file.
pub fn push(file_update: *FileUpdate, chunk: []const u8) !void {
    if (file_update.new == null) {
        if (try file_update.matchesOld(chunk)) {
            file_update.matched += chunk.len;
            return;
        }
        try file_update.diverge();
    }
    file_update.writer.interface.writeAll(chunk) catch return file_update.writer.err.?;
}

/// Puts the new content in place if it differs from the old file. Same content: nothing happens.
pub fn finish(file_update: *FileUpdate) !void {
    if (file_update.new == null) {
        // Every chunk matched. If the old file has the same size, nothing changed. If it's longer,
        // the new content is shorter and still has to be written.
        if (file_update.old) |*old| {
            if (try old.getSize() == file_update.matched) return;
        }
        try file_update.diverge();
    }
    file_update.writer.interface.flush() catch return file_update.writer.err.?;
    // Closed first: Windows may refuse to replace a file that's still open.
    if (file_update.old) |*old| old.file.close(file_update.io);
    file_update.old = null;
    try file_update.new.?.replace(file_update.io);
}

/// Starts the tmp file at the first difference. It begins with the old file's first `matched`
/// bytes: they equal the content pushed so far, which is no longer in memory.
fn diverge(file_update: *FileUpdate) !void {
    file_update.new = try file_update.dir.createFileAtomic(file_update.io, file_update.sub_path, .{ .replace = true });
    file_update.writer = file_update.new.?.file.writer(file_update.io, &file_update.write_buffer);

    if (file_update.matched == 0) return;

    const old = &file_update.old.?;
    try old.seekTo(0);
    try old.interface.streamExact64(&file_update.writer.interface, file_update.matched);
}

/// Whether the old file continues with `chunk`. Moves the old file's reader past it.
fn matchesOld(file_update: *FileUpdate, chunk: []const u8) !bool {
    const old = if (file_update.old) |*old| old else return false;
    var rest = chunk;
    while (rest.len > 0) {
        const old_bytes = old.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return false, // the old file is shorter
            error.ReadFailed => return old.err.?,
        };
        const n = @min(old_bytes.len, rest.len);
        if (!std.mem.eql(u8, old_bytes[0..n], rest[0..n])) return false;
        old.interface.toss(n);
        rest = rest[n..];
    }

    return true;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Updates "file" in `dir` with `chunks`. The old file is read 4 bytes at a time, so a chunk
/// spans several reads, like a 64 KB chunk does with a real buffer.
fn testUpdate(dir: Io.Dir, chunks: []const []const u8) !void {
    var buffer: [4]u8 = undefined;
    var update: FileUpdate = try .init(testing.io, dir, "file", &buffer);
    defer update.deinit();
    for (chunks) |chunk| try update.push(chunk);
    try update.finish();
}

/// Checks that "file" holds `expected` and that no tmp file was left next to it.
fn expectFile(dir: Io.Dir, expected: []const u8) !void {
    const content = try dir.readFileAlloc(testing.io, "file", testing.allocator, .unlimited);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings(expected, content);

    var entries: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(testing.io)) |_| entries += 1;
    try testing.expectEqual(1, entries);
}

test "no old file: the file is created with the content" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try testUpdate(tmp.dir, &.{ "ABCD", "EF" });

    try expectFile(tmp.dir, "ABCDEF");
}

test "no old file and nothing pushed: the file is created empty" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try testUpdate(tmp.dir, &.{});

    try expectFile(tmp.dir, "");
}

test "same content: the old file is kept, not replaced" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "ABCDEFGHIJ" });
    const before = try tmp.dir.statFile(testing.io, "file", .{});

    // Chunk sizes that don't line up with the 4-byte reads.
    try testUpdate(tmp.dir, &.{ "ABC", "DEFGHI", "J" });

    // A replaced file is a new file with its own inode; the mtime could be too coarse to tell.
    try testing.expectEqual(before.inode, (try tmp.dir.statFile(testing.io, "file", .{})).inode);
    try expectFile(tmp.dir, "ABCDEFGHIJ");
}

test "a difference in a later chunk: the matched part is copied, the rest written" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "ABCDEFGHIJ" });

    try testUpdate(tmp.dir, &.{ "ABCD", "EFXH", "IJKL" });

    try expectFile(tmp.dir, "ABCDEFXHIJKL");
}

test "a difference in the first chunk: nothing is copied" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "ABCDEF" });

    try testUpdate(tmp.dir, &.{ "XBCD", "EF" });

    try expectFile(tmp.dir, "XBCDEF");
}

test "the old file is longer: it's cut to the new content" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "ABCDEF" });

    try testUpdate(tmp.dir, &.{"ABCD"});

    try expectFile(tmp.dir, "ABCD");
}

test "the old file is shorter: the new content is written" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "AB" });

    try testUpdate(tmp.dir, &.{"ABCD"});

    try expectFile(tmp.dir, "ABCD");
}
