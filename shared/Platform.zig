//! A target with the host and default ABI resolved.

const builtin = @import("builtin");
const std = @import("std");
const TargetTriple = @import("description.zig").TargetTriple;

const Platform = @This();

arch: std.Target.Cpu.Arch,
os: std.Target.Os.Tag,
abi: std.Target.Abi,

pub fn init(target: TargetTriple) Platform {
    const arch: std.Target.Cpu.Arch = switch (target.arch) {
        .unset => return .{ .arch = builtin.cpu.arch, .os = builtin.os.tag, .abi = builtin.abi },
        inline else => |a| @field(std.Target.Cpu.Arch, @tagName(a)),
    };
    const os: std.Target.Os.Tag = switch (target.os) {
        .unset => unreachable,
        inline else => |o| @field(std.Target.Os.Tag, @tagName(o)),
    };
    return .{
        .arch = arch,
        .os = os,
        .abi = switch (target.abi) {
            .unset => std.Target.Abi.default(arch, os),
            inline else => |a| @field(std.Target.Abi, @tagName(a)),
        },
    };
}

pub fn triple(p: Platform, arena: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{ @tagName(p.arch), @tagName(p.os), @tagName(p.abi) });
}

test "an omitted ABI uses the platform default and an explicit none stays none" {
    const linux = init(.{ .arch = .x86_64, .os = .linux });
    const explicit = init(.{ .arch = .x86_64, .os = .linux, .abi = .none });
    try std.testing.expectEqual(std.Target.Abi.musl, linux.abi);
    try std.testing.expectEqual(std.Target.Abi.none, explicit.abi);
}
