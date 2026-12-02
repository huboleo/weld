//! Build-time tool: hashes the runtime's files and writes `pub const hash = "<hex>";` to a Zig
//! file, which weld imports as the module `runtime_hash`. The hash names the runtime's folder in
//! weld's home (`<home>/runtime/<hash>/`).
//!
//! Usage: runtime_hash <output.zig> (<sub_path> <file>)...
//!
//! Each file's sub-path is hashed along with its contents, so the folder's layout is part of the
//! hash: moving a file inside it gives a new hash even if no contents changed.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or args.len % 2 != 0) {
        std.process.fatal("usage: runtime_hash <output.zig> (<sub_path> <file>)...", .{});
    }

    var hasher: std.crypto.hash.Blake3 = .init(.{});
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        const data = try cwd.readFileAlloc(io, args[i + 1], arena, .unlimited);
        hashPart(&hasher, args[i]);
        hashPart(&hasher, data);
    }

    // 16 bytes, like Zig's own cache: unique enough, and keeps paths short (Windows).
    var digest: [16]u8 = undefined;
    hasher.final(&digest);

    const source = try std.fmt.allocPrint(arena, "pub const hash = \"{s}\";\n", .{&std.fmt.bytesToHex(digest, .lower)});
    try cwd.writeFile(io, .{ .sub_path = args[1], .data = source });
}

/// Hashes the part's length before the part, so ("ab", "c") and ("a", "bc") differ.
fn hashPart(hasher: *std.crypto.hash.Blake3, part: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, part.len, .little);
    hasher.update(&len);
    hasher.update(part);
}
