//! Writes and reads a struct of slices as one binary file: a header with a magic number, the
//! format version and each slice's length, then each slice's bytes. Native byte order: the files
//! never leave the machine that wrote them.

const std = @import("std");
pub const StringTable = @import("StringTable.zig");

/// Writes `value`. `T` must be a struct whose fields are all slices, with `pub const magic: u32`
/// and `pub const version: u32`, so each format names itself.
pub fn write(comptime T: type, writer: *std.Io.Writer, value: T) std.Io.Writer.Error!void {
    comptime checkType(T);
    const names = comptime std.meta.fieldNames(T);

    var header: [2 + names.len]u32 = undefined;
    header[0] = T.magic;
    header[1] = T.version;

    var data: [1 + names.len][]const u8 = undefined;
    data[0] = std.mem.asBytes(&header);
    inline for (names, 0..) |name, i| {
        const slice = @field(value, name);
        header[2 + i] = @intCast(slice.len);
        data[1 + i] = std.mem.sliceAsBytes(slice);
    }
    try writer.writeVecAll(&data);
}

/// Reads what `write` wrote, into slices allocated in `arena`. `size` is the file's size in bytes:
/// the header's lengths must add up to it exactly. That's checked before anything is allocated, so
/// a damaged header can't make weld allocate gigabytes.
pub fn read(comptime T: type, arena: std.mem.Allocator, reader: *std.Io.Reader, size: u64) !T {
    comptime checkType(T);
    const names = comptime std.meta.fieldNames(T);
    const types = comptime std.meta.fieldTypes(T);

    var header: [2 + names.len]u32 = undefined;
    try reader.readSliceAll(std.mem.asBytes(&header));

    if (header[0] != T.magic) return error.WrongFormat;
    if (header[1] != T.version) return error.WrongVersion;

    // In u64: a length near 4 billion times a 16-byte item doesn't fit in u32.
    var expected: u64 = @sizeOf(@TypeOf(header));
    inline for (types, 0..) |Field, i| {
        expected += @as(u64, header[2 + i]) * @sizeOf(@typeInfo(Field).pointer.child);
    }

    if (expected != size) return error.WrongSize;

    // Each slice gets its own allocation, so its items are aligned without padding in the file.
    var value: T = undefined;
    var data: [names.len][]u8 = undefined;

    inline for (names, types, 0..) |name, Field, i| {
        const items = try arena.alloc(@typeInfo(Field).pointer.child, header[2 + i]);
        @field(value, name) = items;
        data[i] = std.mem.sliceAsBytes(items);
    }

    try reader.readVecAll(&data);
    return value;
}

/// Runs while compiling and stops the compile if `T` can't be saved as raw bytes and loaded back.
/// `T` must name its format with `magic` and `version` declarations, and every field must be a
/// slice: its length goes into the header and its items into the file. Each slice's item type is
/// checked by `checkElement`. Example: `struct { names: []const u8, targets: []const Target }`.
fn checkType(comptime T: type) void {
    if (!@hasDecl(T, "magic") or !@hasDecl(T, "version")) {
        @compileError(@typeName(T) ++ " needs `pub const magic: u32` and `pub const version: u32`");
    }

    for (std.meta.fieldNames(T), std.meta.fieldTypes(T)) |name, Field| {
        const info = @typeInfo(Field);
        if (info != .pointer or info.pointer.size != .slice) {
            @compileError(@typeName(T) ++ "." ++ name ++ " must be a slice");
        }
        checkElement(info.pointer.child, @typeName(T) ++ "." ++ name);
    }
}

/// Stops the compile unless `E`, the item type of one of `T`'s slices, can be copied to the file
/// byte for byte: loaded back on another run, the bytes must mean the same thing, and the same
/// value must always give the same bytes. That rules out:
/// - pointers and slices inside an item: their bytes are an address, which means nothing in
///   another process. Only `T`'s own fields are slices: `write` takes those apart into a length
///   and the items. Inside an item, text is a `String` instead, a position in `string_bytes`;
/// - structs without `extern`: Zig may reorder their fields;
/// - unused bits: padding in a struct, or a `u24` or `enum(u2)` that doesn't fill its bytes.
///   They hold leftover memory, so the same data could give a different file each time.
/// Struct fields are checked the same way, one by one. `where` is the field's path, e.g.
/// `Description.targets.name`, so the error says which field is wrong.
fn checkElement(comptime E: type, comptime where: []const u8) void {
    switch (@typeInfo(E)) {
        .int, .@"enum" => if (@bitSizeOf(E) != 8 * @sizeOf(E)) {
            @compileError(where ++ ": " ++ @typeName(E) ++ " doesn't fill its bytes; use a whole number of bytes, e.g. u8, u32 or enum(u32)");
        },
        .@"struct" => |s| {
            if (s.layout != .@"extern") {
                @compileError(where ++ ": " ++ @typeName(E) ++ " must be an extern struct");
            }

            var size: usize = 0;
            for (s.field_names, s.field_types) |name, Field| {
                checkElement(Field, where ++ "." ++ name);
                size += @sizeOf(Field);
            }

            if (size != @sizeOf(E)) {
                @compileError(where ++ ": " ++ @typeName(E) ++ " has padding; put fields with larger alignment first, and fill any gap at the end with an explicit field");
            }
        },
        else => @compileError(where ++ ": " ++ @typeName(E) ++ " can't be written as raw bytes"),
    }
}

// ---------------------------------------------------------------- tests

// Zig only runs the tests of files a test reaches, and StringTable is reached only through here.
test {
    _ = StringTable;
}

const testing = std.testing;

const Example = struct {
    pub const magic: u32 = 0x54534554;
    pub const version: u32 = 1;

    bytes: []const u8,
    points: []const Point,

    const Point = extern struct { x: u32, y: u32 };
};

const example: Example = .{ .bytes = "ab", .points = &.{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } } };

/// `value` as `write` writes it. The caller frees the bytes.
fn testWrite(value: Example) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try write(Example, &output.writer, value);
    return output.toOwnedSlice();
}

/// Reads `bytes` as the whole file. The arena is `testing.failing_allocator` where a test checks
/// that nothing is allocated before the error.
fn testRead(arena: std.mem.Allocator, bytes: []const u8) !Example {
    var reader: std.Io.Reader = .fixed(bytes);
    return read(Example, arena, &reader, bytes.len);
}

test "write: the header, then each slice's bytes in field order" {
    const bytes = try testWrite(example);
    defer testing.allocator.free(bytes);

    // magic, version, then the two lengths: 2 bytes and 2 points.
    const header = [_]u32{ Example.magic, Example.version, 2, 2 };
    try testing.expectEqualSlices(u8, std.mem.asBytes(&header) ++ "ab" ++ std.mem.asBytes(example.points[0..2]), bytes);
}

test "read: gives back what write wrote" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try testWrite(example);
    defer testing.allocator.free(bytes);

    try testing.expectEqualDeep(example, try testRead(arena.allocator(), bytes));
}

test "read: empty slices come back empty" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const empty: Example = .{ .bytes = "", .points = &.{} };
    const bytes = try testWrite(empty);
    defer testing.allocator.free(bytes);

    try testing.expectEqualDeep(empty, try testRead(arena.allocator(), bytes));
}

test "read: another format or another version is refused" {
    const bytes = try testWrite(example);
    defer testing.allocator.free(bytes);
    // The header's u32s, so single numbers can be changed.
    const header = std.mem.bytesAsSlice(u32, bytes[0..16]);

    header[1] = Example.version + 1;
    try testing.expectError(error.WrongVersion, testRead(testing.failing_allocator, bytes));

    header[0] = 0x4E4F534A; // "JSON"
    try testing.expectError(error.WrongFormat, testRead(testing.failing_allocator, bytes));
}

test "read: a damaged length is caught before anything is allocated" {
    const bytes = try testWrite(example);
    defer testing.allocator.free(bytes);
    // `points` claims about 4 billion items, over 30 GB, in a file of 34 bytes.
    std.mem.bytesAsSlice(u32, bytes[0..16])[3] = std.math.maxInt(u32);

    try testing.expectError(error.WrongSize, testRead(testing.failing_allocator, bytes));
}

test "read: a cut-off file is refused" {
    const bytes = try testWrite(example);
    defer testing.allocator.free(bytes);

    // One byte missing: the lengths no longer add up to the size.
    try testing.expectError(error.WrongSize, testRead(testing.failing_allocator, bytes[0 .. bytes.len - 1]));
    // Not even a whole header.
    try testing.expectError(error.EndOfStream, testRead(testing.failing_allocator, bytes[0..10]));
}
