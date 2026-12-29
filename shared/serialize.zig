//! The header holds the magic, version and one u32 per field, in declaration order.
//! A slice stores its length there, a u32 its value and a ?u32 its presence (0 or 1).
//! The payload holds slice items and present optional values in the same order.
//! Native byte order is fine because the files stay on this machine.

const std = @import("std");
pub const StringTable = @import("StringTable.zig");

/// Writes `value`. `T` must be a struct with `pub const magic: u32`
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
        const field = &@field(value, name);
        switch (@TypeOf(field.*)) {
            u32 => {
                header[2 + i] = field.*;
                data[1 + i] = "";
            },
            ?u32 => {
                header[2 + i] = @intFromBool(field.* != null);
                data[1 + i] = if (field.*) |*n| std.mem.asBytes(n) else "";
            },
            else => {
                header[2 + i] = @intCast(field.len);
                data[1 + i] = std.mem.sliceAsBytes(field.*);
            },
        }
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
        if (Field == u32) continue;
        if (Field == ?u32) {
            if (header[2 + i] > 1) return error.WrongSize;
            expected += header[2 + i] * @sizeOf(u32);
            continue;
        }
        expected += @as(u64, header[2 + i]) * @sizeOf(@typeInfo(Field).pointer.child);
    }

    if (expected != size) return error.WrongSize;

    // Each slice gets its own allocation, so its items are aligned without padding in the file.
    var value: T = undefined;
    var data: [names.len][]u8 = undefined;

    inline for (names, types, 0..) |name, Field, i| {
        const field = &@field(value, name);
        switch (Field) {
            u32 => {
                field.* = header[2 + i];
                data[i] = &.{};
            },
            ?u32 => {
                field.* = if (header[2 + i] == 1) 0 else null;
                data[i] = if (field.*) |*n| std.mem.asBytes(n) else &.{};
            },
            else => {
                const items = try arena.alloc(@typeInfo(Field).pointer.child, header[2 + i]);
                field.* = items;
                data[i] = std.mem.sliceAsBytes(items);
            },
        }
    }

    try reader.readVecAll(&data);
    return value;
}

/// Runs while compiling and stops the compile if `T` can't be saved as raw bytes and loaded back.
fn checkType(comptime T: type) void {
    if (!@hasDecl(T, "magic") or !@hasDecl(T, "version")) {
        @compileError(@typeName(T) ++ " needs `pub const magic: u32` and `pub const version: u32`");
    }

    for (std.meta.fieldNames(T), std.meta.fieldTypes(T)) |name, Field| {
        if (Field == u32 or Field == ?u32) continue;
        const info = @typeInfo(Field);
        if (info != .pointer or info.pointer.size != .slice) {
            @compileError(@typeName(T) ++ "." ++ name ++ " must be a slice, u32 or ?u32");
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

test "scalar values live in the header and optional values follow the presence word" {
    const Record = struct {
        pub const magic: u32 = Example.magic;
        pub const version: u32 = 1;
        id: u32,
        index: ?u32,
        bytes: []const u8,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]?u32{ null, 0, std.math.maxInt(u32) }) |index| {
        const value: Record = .{ .id = 42, .index = index, .bytes = "ab" };
        var buffer: [26]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try write(Record, &writer, value);
        const header = [_]u32{ Record.magic, 1, 42, @intFromBool(index != null), 2 };
        try testing.expectEqualSlices(u8, std.mem.asBytes(&header), buffer[0..20]);
        try testing.expectEqual(@as(usize, if (index != null) 26 else 22), writer.buffered().len);
        var reader: std.Io.Reader = .fixed(writer.buffered());
        try testing.expectEqualDeep(value, try read(Record, arena.allocator(), &reader, writer.buffered().len));
    }

    // Even if the file has enough bytes, an optional can't contain two items.
    const invalid = [_]u32{ Record.magic, 1, 42, 2, 0, 7, 8 };
    var reader: std.Io.Reader = .fixed(std.mem.asBytes(&invalid));
    try testing.expectError(error.WrongSize, read(Record, testing.failing_allocator, &reader, @sizeOf(@TypeOf(invalid))));
}
