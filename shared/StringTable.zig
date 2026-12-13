//! Builds the text and lists of a serialized format. `bytes` holds every string once, each ended
//! by a 0; `lists` holds every list as its length, then its items. Records store a `String` or a
//! `List`, a position in these arrays, instead of a pointer.

const std = @import("std");
const Allocator = std.mem.Allocator;

const StringTable = @This();

bytes: std.ArrayList(u8) = .empty,
lists: std.ArrayList(u32) = .empty,
/// The positions in `bytes` of the strings added so far, hashed by their text, so a string that's
/// already there is found instead of stored again.
known: std.HashMapUnmanaged(u32, void, std.hash_map.StringIndexContext, std.hash_map.default_max_load_percentage) = .empty,

/// A string's position in `bytes`.
pub const String = enum(u32) {
    _,

    /// The text at this position, up to its 0 byte.
    pub fn slice(string: String, bytes: []const u8) [:0]const u8 {
        const rest = bytes[@backingInt(string)..];
        const zero_byte_pos = std.mem.findScalar(u8, rest, 0).?;
        return rest[0..zero_byte_pos :0];
    }
};

/// A list's position in `lists`: there its length, then its items.
pub const List = enum(u32) {
    _,

    /// The items after the length.
    pub fn slice(list: List, lists: []const u32) []const u32 {
        const start = @backingInt(list);
        const length = lists[start];
        const rest = lists[start + 1 ..];
        return rest[0..length];
    }
};

/// Adds `text` and returns its position. Text that's already there isn't stored again: its first
/// position is returned.
pub fn addString(table: *StringTable, arena: Allocator, text: []const u8) Allocator.Error!String {
    // Room first: if this fails, `known` hasn't changed yet.
    try table.bytes.ensureUnusedCapacity(arena, text.len + 1);
    const found = try table.known.getOrPutContextAdapted(
        arena,
        text,
        std.hash_map.StringIndexAdapter{ .bytes = &table.bytes },
        std.hash_map.StringIndexContext{ .bytes = &table.bytes },
    );
    if (found.found_existing) return @fromBackingInt(found.key_ptr.*);

    const start: u32 = @intCast(table.bytes.items.len);
    table.bytes.appendSliceAssumeCapacity(text);
    table.bytes.appendAssumeCapacity(0);
    found.key_ptr.* = start;
    return @fromBackingInt(start);
}

/// Adds a list of numbers and returns its position.
pub fn addList(table: *StringTable, arena: Allocator, items: []const u32) Allocator.Error!List {
    const start: u32 = @intCast(table.lists.items.len);
    try table.lists.ensureUnusedCapacity(arena, items.len + 1);
    table.lists.appendAssumeCapacity(@intCast(items.len));
    table.lists.appendSliceAssumeCapacity(items);
    return @fromBackingInt(start);
}

/// Adds each text with `addString`, then a list of their positions.
pub fn addStringList(table: *StringTable, arena: Allocator, texts: []const []const u8) Allocator.Error!List {
    const start: u32 = @intCast(table.lists.items.len);
    try table.lists.ensureUnusedCapacity(arena, texts.len + 1);
    table.lists.appendAssumeCapacity(@intCast(texts.len));
    for (texts) |text| {
        const string = try table.addString(arena, text);
        table.lists.appendAssumeCapacity(@backingInt(string));
    }
    return @fromBackingInt(start);
}

const testing = std.testing;

test "addString: each text is stored once, ended by a 0" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: StringTable = .{};

    const src = try table.addString(arena.allocator(), "src/");
    const include = try table.addString(arena.allocator(), "include/");
    const src_again = try table.addString(arena.allocator(), "src/");

    try testing.expectEqual(src, src_again);
    try testing.expectEqualSlices(u8, "src/\x00include/\x00", table.bytes.items);
    try testing.expectEqualStrings("src/", src.slice(table.bytes.items));
    try testing.expectEqualStrings("include/", include.slice(table.bytes.items));
}

test "addStringList: keeps the order and repeats, as positions of the texts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: StringTable = .{};

    const main = try table.addString(arena.allocator(), "main.c");
    const list = try table.addStringList(arena.allocator(), &.{ "util.c", "main.c", "util.c" });
    const items = list.slice(table.lists.items);

    try testing.expectEqual(3, items.len);
    try testing.expectEqual(@backingInt(main), items[1]);
    try testing.expectEqual(items[0], items[2]);
    const util: String = @fromBackingInt(items[0]);
    try testing.expectEqualStrings("util.c", util.slice(table.bytes.items));
}

test "addList: the length, then the items, one list after another" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var table: StringTable = .{};

    const first = try table.addList(arena.allocator(), &.{ 4, 7 });
    const empty = try table.addList(arena.allocator(), &.{});
    const last = try table.addList(arena.allocator(), &.{9});

    try testing.expectEqualSlices(u32, &.{ 2, 4, 7, 0, 1, 9 }, table.lists.items);
    try testing.expectEqualSlices(u32, &.{ 4, 7 }, first.slice(table.lists.items));
    try testing.expectEqual(0, empty.slice(table.lists.items).len);
    try testing.expectEqualSlices(u32, &.{9}, last.slice(table.lists.items));
}
