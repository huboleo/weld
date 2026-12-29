const std = @import("std");
const builtin = @import("builtin");
const description = @import("description");
const serialize = @import("serialize");
const StringTable = serialize.StringTable;

// Mirrors of the structs in include/weld/build.h. `extern struct` gives them
// the C layout, so the field order and types must match the header exactly.

/// `weld_strings`: `items` is null when the list was left empty. The entries
/// are optional too, so a NULL passed by the user can be reported, not read.
const WeldStrings = extern struct {
    items: ?[*]const ?[*:0]const u8,
    count: usize,
};

// Keep raw numbers until addTarget has checked them.
const WeldTarget = extern struct {
    arch: c_uint,
    os: c_uint,
    abi: c_uint,
};

/// `weld_executable_options`: `name` is null when it was left out.
const ExecutableOptions = extern struct {
    name: ?[*:0]const u8,
    sources: WeldStrings,
    includes: WeldStrings,
    c_standard: c_uint,
    cpp_standard: c_uint,
    target: WeldTarget,
    optimization: c_uint,
    compiler_flags: WeldStrings,
    output_path: ?[*:0]const u8,
};

/// `weld_library_options`
const LibraryOptions = extern struct {
    name: ?[*:0]const u8,
    sources: WeldStrings,
    includes: WeldStrings,
    public_includes: WeldStrings,
    c_standard: c_uint,
    cpp_standard: c_uint,
    target: WeldTarget,
    optimization: c_uint,
    compiler_flags: WeldStrings,
    output_path: ?[*:0]const u8,
};

const ProfileOptions = extern struct {
    name: ?[*:0]const u8,
    optimization: c_uint,
    compiler_flags: WeldStrings,
};

const Options = union(description.Target.Kind) {
    executable: ExecutableOptions,
    library: LibraryOptions,
};

const Build = struct {
    arena: std.mem.Allocator,
    table: StringTable = .{},
    targets: std.ArrayList(description.Target) = .empty,
    libraries: std.ArrayList(std.ArrayList(u32)) = .empty,
    profiles: std.ArrayList(description.Profile) = .empty,
    default_profile: ?u32 = null,
};

/// A script keeps a stable handle even when the target or profile array grows.
const Handle = struct {
    build: *Build,
    index: union(enum) { target: u32, profile: u32 },

    fn targetIndex(self: Handle, function: []const u8) u32 {
        return switch (self.index) {
            .target => |i| i,
            .profile => fail("{s}: expected a target, got a profile", .{function}),
        };
    }
};

extern fn build(b: *Build) void;

comptime {
    // The test runner has its own `main`, so ours is exported only outside tests.
    if (!builtin.is_test) @export(&main, .{ .name = "main" });
}

fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    const args = argv[0..@intCast(argc)];

    var path: ?[:0]u8 = null;
    var i: usize = 1;

    while (i < args.len) {
        const arg = std.mem.span(args[i]);
        if (std.mem.eql(u8, arg, "--out")) {
            if (i + 1 == args.len) {
                std.debug.print("--out needs a path\n", .{});
                return 1;
            }

            path = std.mem.span(args[i + 1]);
            i += 2;
        } else {
            std.debug.print("unknown argument: {s}\n", .{arg});
            return 1;
        }
    }

    const out = path orelse {
        std.debug.print("usage: {s} --out <path>\n", .{args[0]});
        return 1;
    };

    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var b: Build = .{ .arena = allocator };

    build(&b);

    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();

    writeDescription(io, out, &b) catch |err| {
        std.debug.print("cannot write {s}: {t}\n", .{ out, err });
        return 1;
    };

    return 0;
}

/// Writes the description to `path` in the binary format, replacing any old file.
fn writeDescription(io: std.Io, path: []const u8, b: *Build) !void {
    // Links from different targets can be interleaved until build() returns.
    for (b.targets.items, b.libraries.items) |*target, libraries| {
        target.libraries = try b.table.addList(b.arena, libraries.items);
    }

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    // No buffer: `serialize.write` hands all its parts to the OS in one write.
    var file_writer = file.writer(io, &.{});
    serialize.write(description.Description, &file_writer.interface, .{
        .string_bytes = b.table.bytes.items,
        .lists = b.table.lists.items,
        .targets = b.targets.items,
        .profiles = b.profiles.items,
        .default_profile = b.default_profile,
    }) catch return file_writer.err.?;
}

fn targetTriple(raw: WeldTarget, function: []const u8, name: []const u8) description.TargetTriple {
    const target: description.TargetTriple = .{
        .arch = toEnum(description.Arch, raw.arch, .unset, .{ .function = function, .target = name, .field = "target.arch" }),
        .os = toEnum(description.Os, raw.os, .unset, .{ .function = function, .target = name, .field = "target.os" }),
        .abi = toEnum(description.Abi, raw.abi, .unset, .{ .function = function, .target = name, .field = "target.abi" }),
    };
    if (!target.isComplete()) {
        fail("{s}(\"{s}\"): set both target.arch and target.os or omit target for the host", .{ function, name });
    }
    return target;
}

fn checkedName(raw_name: ?[*:0]const u8, function: []const u8) []const u8 {
    const name = std.mem.span(raw_name orelse "");
    if (name.len == 0) {
        fail("{s}: name is missing", .{function});
    }
    if (!description.isValidName(name)) {
        fail("{s}(\"{s}\"): a name may only contain letters, digits, '_', '-' and '.', and can't start with '.' or '-'", .{ function, name });
    }
    return name;
}

fn compilerFlags(arena: std.mem.Allocator, list: WeldStrings, function: []const u8, name: []const u8) ![]const []const u8 {
    const flags = try stringSlices(arena, list, .{ .function = function, .target = name, .field = "compiler_flags" });
    for (flags, 0..) |flag, i| {
        if (flag.len == 0) fail("{s}(\"{s}\"): compiler_flags[{d}] is empty", .{ function, name, i });
        if (flagConflict(flag)) |reason| {
            fail("{s}(\"{s}\"): compiler_flags[{d}] contains '{s}', {s}", .{ function, name, i, flag, reason });
        }
    }
    return flags;
}

fn addTarget(b: *Build, options: Options) !*Handle {
    switch (options) {
        // Compiled once per kind: o is that kind's options struct, kind is known at compile time.
        inline else => |o, kind| {
            const function = "weld_add_" ++ @tagName(kind);

            const name = checkedName(o.name, function);
            const output_path = std.mem.span(o.output_path orelse "");
            if (std.mem.findScalar(u8, output_path, '\\') != null) {
                fail("{s}(\"{s}\"): use '/' as the path separator in output_path", .{ function, name });
            }
            if (output_path.len != 0 and !description.isValidOutputPath(output_path)) {
                fail("{s}(\"{s}\"): output_path '{s}' must be a relative file path without '.' or '..' components", .{ function, name, output_path });
            }

            for (b.targets.items) |existing| {
                const existing_name = existing.name.slice(b.table.bytes.items);
                if (std.ascii.eqlIgnoreCase(existing_name, name)) {
                    fail("{s}(\"{s}\"): a target named \"{s}\" already exists", .{ function, name, existing_name });
                }
            }

            const sources = try pathSlices(b.arena, o.sources, .{ .function = function, .target = name, .field = "sources" });
            if (sources.len == 0) {
                fail("{s}(\"{s}\"): sources is missing", .{ function, name });
            }

            const includes = try pathSlices(b.arena, o.includes, .{ .function = function, .target = name, .field = "includes" });

            const public_includes = if (kind == .library)
                try pathSlices(b.arena, o.public_includes, .{ .function = function, .target = name, .field = "public_includes" })
            else
                &.{};

            const c_standard = toEnum(description.CStandard, o.c_standard, .gnu17, .{ .function = function, .target = name, .field = "c_standard" });
            const cpp_standard = toEnum(description.CppStandard, o.cpp_standard, .@"c++23", .{ .function = function, .target = name, .field = "cpp_standard" });

            const target = targetTriple(o.target, function, name);
            const optimization = toEnum(description.Optimization, o.optimization, .unset, .{ .function = function, .target = name, .field = "optimization" });
            const flags = try compilerFlags(b.arena, o.compiler_flags, function, name);

            try b.targets.append(b.arena, .{
                .kind = kind,
                .name = try b.table.addString(b.arena, name),
                .sources = try b.table.addStringList(b.arena, sources),
                .includes = try b.table.addStringList(b.arena, includes),
                .public_includes = try b.table.addStringList(b.arena, public_includes),
                .libraries = undefined, // Filled in by writeDescription.
                .c_standard = c_standard,
                .cpp_standard = cpp_standard,
                .target = target,
                .optimization = optimization,
                .compiler_flags = try b.table.addStringList(b.arena, flags),
                .output_path = try b.table.addString(b.arena, output_path),
            });

            try b.libraries.append(b.arena, .empty);
            const handle = try b.arena.create(Handle);
            handle.* = .{ .build = b, .index = .{ .target = @intCast(b.targets.items.len - 1) } };
            return handle;
        },
    }
}

export fn weld_add_executable(b: *Build, options: ?*const ExecutableOptions) *Handle {
    const o = options orelse fail("weld_add_executable: options is NULL", .{});
    return addTarget(b, .{ .executable = o.* }) catch @panic("out of memory");
}

export fn weld_add_library(b: *Build, options: ?*const LibraryOptions) *Handle {
    const o = options orelse fail("weld_add_library: options is NULL", .{});
    return addTarget(b, .{ .library = o.* }) catch @panic("out of memory");
}

fn targetString(b: *Build, target: WeldTarget, raw_name: ?[*:0]const u8, comptime kind: enum { name, path }) ![*:0]const u8 {
    const function = "weld_target_" ++ @tagName(kind);
    const name = std.mem.span(raw_name orelse "");
    if (name.len == 0) fail("{s}: name is missing", .{function});
    if (kind == .path) {
        if (!description.isValidOutputPath(name)) fail("{s}: invalid output path '{s}'", .{ function, name });
    } else if (!description.isValidName(name)) {
        fail("{s}: invalid target name '{s}'", .{ function, name });
    }

    const platform = description.Platform.init(targetTriple(target, function, name));
    const triple = try platform.triple(b.arena);
    if (kind == .path) return try std.fmt.allocPrintSentinel(b.arena, "{s}/{s}", .{ triple, name }, 0);
    return try std.fmt.allocPrintSentinel(b.arena, "{s}-{s}", .{ name, triple }, 0);
}

export fn weld_target_name(b: *Build, target: WeldTarget, name: ?[*:0]const u8) [*:0]const u8 {
    return targetString(b, target, name, .name) catch @panic("out of memory");
}

export fn weld_target_path(b: *Build, target: WeldTarget, name: ?[*:0]const u8) [*:0]const u8 {
    return targetString(b, target, name, .path) catch @panic("out of memory");
}

fn addProfile(b: *Build, o: ProfileOptions) !*Handle {
    const function = "weld_add_profile";
    const name = checkedName(o.name, function);
    for (b.profiles.items) |existing| {
        const existing_name = existing.name.slice(b.table.bytes.items);
        if (std.ascii.eqlIgnoreCase(existing_name, name)) {
            fail("{s}(\"{s}\"): a profile named \"{s}\" already exists", .{ function, name, existing_name });
        }
    }

    const optimization = toEnum(description.Optimization, o.optimization, .unset, .{ .function = function, .target = name, .field = "optimization" });
    const flags = try compilerFlags(b.arena, o.compiler_flags, function, name);
    try b.profiles.append(b.arena, .{
        .name = try b.table.addString(b.arena, name),
        .optimization = optimization,
        .compiler_flags = try b.table.addStringList(b.arena, flags),
    });

    const handle = try b.arena.create(Handle);
    handle.* = .{ .build = b, .index = .{ .profile = @intCast(b.profiles.items.len - 1) } };
    return handle;
}

export fn weld_add_profile(b: *Build, options: ?*const ProfileOptions) *Handle {
    const o = options orelse fail("weld_add_profile: options is NULL", .{});
    return addProfile(b, o.*) catch @panic("out of memory");
}

export fn weld_set_default_profile(profile: ?*Handle) void {
    const handle = profile orelse fail("weld_set_default_profile: profile is NULL", .{});
    const index = switch (handle.index) {
        .profile => |i| i,
        .target => fail("weld_set_default_profile: expected a profile, got a target", .{}),
    };
    const b = handle.build;
    if (b.default_profile) |previous| {
        if (previous == index) return;
        const name = b.profiles.items[previous].name.slice(b.table.bytes.items);
        fail("weld_set_default_profile: \"{s}\" is already the default profile", .{name});
    }
    b.default_profile = index;
}

/// Records that `target` links `lib`, by their positions in the build. `kind` is the kind of target
/// the calling function takes.
fn link(comptime kind: description.Target.Kind, maybe_target: ?*Handle, maybe_lib: ?*Handle) !void {
    const function = "weld_" ++ @tagName(kind) ++ "_link";
    const target = maybe_target orelse fail("{s}: target is NULL", .{function});
    const lib = maybe_lib orelse fail("{s}: lib is NULL", .{function});

    const b = target.build;
    const target_index = target.targetIndex(function);
    const lib_index = lib.targetIndex(function);
    const target_name = b.targets.items[target_index].name.slice(b.table.bytes.items);
    const lib_name = b.targets.items[lib_index].name.slice(b.table.bytes.items);

    // In C, passing the wrong kind of handle is only a warning, so both kinds are checked here.
    if (b.targets.items[target_index].kind != kind) {
        const expected = switch (kind) {
            .executable => "an executable",
            .library => "a library",
        };
        fail("{s}(\"{s}\"): \"{s}\" is not {s}", .{ function, target_name, target_name, expected });
    }
    if (b.targets.items[lib_index].kind != .library) {
        fail("{s}(\"{s}\"): \"{s}\" is not a library, only libraries can be linked", .{ function, target_name, lib_name });
    }

    if (target_index == lib_index) {
        fail("{s}(\"{s}\"): a library can't link itself", .{ function, target_name });
    }

    const libraries = &b.libraries.items[target_index];
    if (std.mem.findScalar(u32, libraries.items, lib_index) != null) return;

    // Nothing can link an executable, so it can't be part of a cycle.
    if (kind == .library) {
        var visited: std.bit_set.Dynamic = try .initEmpty(b.arena, b.targets.items.len);
        defer visited.deinit(b.arena);
        if (reaches(b, lib_index, target_index, &visited)) {
            fail("{s}(\"{s}\"): \"{s}\" already links \"{s}\", directly or through other libraries, so this link would make a cycle", .{ function, target_name, lib_name, target_name });
        }
    }
    try libraries.append(b.arena, lib_index);
}

/// Whether `to` can be reached from `from` by following links. `visited` marks the targets
/// already walked, so each one is walked at most once.
fn reaches(b: *const Build, from: u32, to: u32, visited: *std.bit_set.Dynamic) bool {
    if (from == to) return true;
    if (visited.isSet(from)) return false;
    visited.set(from);

    for (b.libraries.items[from].items) |library| {
        if (reaches(b, library, to, visited)) return true;
    }
    return false;
}

export fn weld_executable_link(target: ?*Handle, lib: ?*Handle) void {
    link(.executable, target, lib) catch @panic("out of memory");
}

export fn weld_library_link(target: ?*Handle, lib: ?*Handle) void {
    link(.library, target, lib) catch @panic("out of memory");
}

fn pathSlices(arena: std.mem.Allocator, list: WeldStrings, origin: Origin) ![]const []const u8 {
    const paths = try stringSlices(arena, list, origin);
    for (paths, 0..) |path, i| {
        if (std.mem.findScalar(u8, path, '\\') != null) {
            fail("{s}(\"{s}\"): use '/' as the path separator in {s}[{d}]", .{ origin.function, origin.target, origin.field, i });
        }
    }
    return paths;
}

/// Borrow the script's text until addTarget copies it into the string table.
fn stringSlices(arena: std.mem.Allocator, list: WeldStrings, origin: Origin) ![]const []const u8 {
    if (list.count == 0) return &.{};
    const items = list.items orelse fail("{s}(\"{s}\"): {s}.items is NULL but count is {d}", .{ origin.function, origin.target, origin.field, list.count });

    const slices = try arena.alloc([]const u8, list.count);
    for (items[0..list.count], slices, 0..) |item, *slot, i| {
        const ptr = item orelse fail("{s}(\"{s}\"): {s}[{d}] is NULL", .{ origin.function, origin.target, origin.field, i });
        slot.* = std.mem.span(ptr);
    }

    return slices;
}

/// Check each argument independently. Values such as the path after -include are allowed.
fn flagConflict(flag: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, flag, "@")) return "response files are not supported";
    if (std.mem.eql(u8, flag, "--")) return "remove the end-of-options marker";

    const option = if (std.mem.cutScalar(u8, flag, '=')) |pair| pair[0] else flag;
    if (std.mem.eql(u8, option, "-target") or std.mem.eql(u8, option, "--target") or
        std.mem.eql(u8, option, "-arch") or std.mem.eql(u8, flag, "-m32") or std.mem.eql(u8, flag, "-m64"))
        return "use target instead";
    if (std.mem.startsWith(u8, flag, "-I") or std.mem.eql(u8, option, "--include-directory"))
        return "use includes instead";
    if (std.mem.eql(u8, option, "-std") or std.mem.eql(u8, option, "--std") or std.mem.eql(u8, flag, "-ansi"))
        return "use c_standard or cpp_standard instead";
    if (std.mem.startsWith(u8, flag, "-O") and (flag.len == 2 or std.ascii.isDigit(flag[2]) or
        std.mem.eql(u8, flag, "-Os") or std.mem.eql(u8, flag, "-Oz") or
        std.mem.eql(u8, flag, "-Og") or std.mem.eql(u8, flag, "-Ofast")))
        return "use optimization instead";

    if (std.mem.startsWith(u8, flag, "-x") or std.mem.eql(u8, option, "--language") or
        std.mem.eql(u8, flag, "-ObjC") or std.mem.eql(u8, flag, "-ObjC++"))
        return "weld selects the language from the source file";
    if (std.mem.eql(u8, flag, "-openmp") or std.mem.startsWith(u8, flag, "-object-file-name=")) return null;
    if (std.mem.startsWith(u8, flag, "-o") or std.mem.eql(u8, option, "--output")) return "weld sets the output path";

    if (std.mem.eql(u8, option, "-Xclang") or std.mem.eql(u8, option, "-Xpreprocessor") or
        std.mem.startsWith(u8, flag, "-Wp,") or std.mem.eql(u8, option, "--config"))
        return "pass compiler flags directly";
    if (std.mem.startsWith(u8, flag, "-print-") or std.mem.startsWith(u8, flag, "--print-"))
        return "remove the compiler query";
    for ([_][]const u8{
        "-###", "-help", "--help", "--help-hidden", "--version", "-dumpmachine", "-dumpversion",
    }) |query| {
        if (std.mem.eql(u8, flag, query)) return "remove the compiler query";
    }
    if (std.mem.eql(u8, option, "-save-temps") or std.mem.eql(u8, option, "--save-temps"))
        return "weld manages intermediate files";
    for ([_][]const u8{
        "-c",        "-S",        "-E",                    "-fsyntax-only",    "-emit-llvm", "--compile",     "--assemble", "--preprocess",
        "-emit-ast", "-emit-cir", "-emit-interface-stubs", "-emit-merged-ifs", "--analyze",  "-fdriver-only",
    }) |mode| {
        if (std.mem.eql(u8, flag, mode)) return "weld sets the compilation mode";
    }
    for ([_][]const u8{ "-MF", "-MT", "-MQ", "-MJ" }) |prefix| {
        if (std.mem.startsWith(u8, flag, prefix)) return "weld manages dependency files";
    }
    for ([_][]const u8{
        "-M",             "-MM",                 "-MD",                  "-MMD",                      "-MG", "-MP", "-MV",
        "--dependencies", "--user-dependencies", "--write-dependencies", "--write-user-dependencies",
    }) |dep| {
        if (std.mem.eql(u8, flag, dep)) return "weld manages dependency files";
    }
    return null;
}

/// Zero means the script left the field out.
fn toEnum(comptime E: type, number: c_uint, default: E, origin: Origin) E {
    if (number == 0) return default;

    return std.enums.fromInt(E, number) orelse
        fail("{s}(\"{s}\"): {s} has an unknown value {d}", .{ origin.function, origin.target, origin.field, number });
}

/// Where a value came from, for error messages:
/// `weld_add_executable("app"): sources[1] is NULL`.
const Origin = struct {
    function: []const u8,
    target: []const u8,
    field: []const u8,
};

/// For mistakes in the build script: prints the message to stderr and exits
/// with code 1. weld shows the script's stderr to the user.
fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}

/// Fails when mirrored types in zig and original translated from
/// build.h differ in size, number of fields, or the offset of any field.
/// A field missing from Original is a compile error.
fn expectSameLayout(comptime Mirror: type, comptime Original: type) !void {
    const names = comptime std.meta.fieldNames(Mirror);
    try std.testing.expectEqual(std.meta.fieldNames(Original).len, names.len);
    try std.testing.expectEqual(@sizeOf(Original), @sizeOf(Mirror));
    inline for (names) |name| {
        try std.testing.expectEqual(@offsetOf(Original, name), @offsetOf(Mirror, name));
    }
}

test "mirrored types have the same layout as in build.h" {
    // build.h translated to Zig by translate-c (see build.zig).
    const c = @import("build_h");
    try expectSameLayout(WeldStrings, c.weld_strings);
    try expectSameLayout(WeldTarget, c.weld_target);
    try expectSameLayout(ExecutableOptions, c.weld_executable_options);
    try expectSameLayout(LibraryOptions, c.weld_library_options);
    try expectSameLayout(ProfileOptions, c.weld_profile_options);
}

test "standards have the same numbers as in build.h" {
    const c = @import("build_h");
    const CStandard = description.CStandard;
    const CppStandard = description.CppStandard;

    try std.testing.expectEqual(CStandard.c99, std.enums.fromInt(CStandard, c.WELD_C_99));
    try std.testing.expectEqual(CStandard.c11, std.enums.fromInt(CStandard, c.WELD_C_11));
    try std.testing.expectEqual(CStandard.c17, std.enums.fromInt(CStandard, c.WELD_C_17));
    try std.testing.expectEqual(CStandard.c23, std.enums.fromInt(CStandard, c.WELD_C_23));
    try std.testing.expectEqual(CStandard.gnu99, std.enums.fromInt(CStandard, c.WELD_C_GNU99));
    try std.testing.expectEqual(CStandard.gnu11, std.enums.fromInt(CStandard, c.WELD_C_GNU11));
    try std.testing.expectEqual(CStandard.gnu17, std.enums.fromInt(CStandard, c.WELD_C_GNU17));
    try std.testing.expectEqual(CStandard.gnu23, std.enums.fromInt(CStandard, c.WELD_C_GNU23));

    try std.testing.expectEqual(CppStandard.@"c++11", std.enums.fromInt(CppStandard, c.WELD_CPP_11));
    try std.testing.expectEqual(CppStandard.@"c++14", std.enums.fromInt(CppStandard, c.WELD_CPP_14));
    try std.testing.expectEqual(CppStandard.@"c++17", std.enums.fromInt(CppStandard, c.WELD_CPP_17));
    try std.testing.expectEqual(CppStandard.@"c++20", std.enums.fromInt(CppStandard, c.WELD_CPP_20));
    try std.testing.expectEqual(CppStandard.@"c++23", std.enums.fromInt(CppStandard, c.WELD_CPP_23));

    // 0 means "not set", so it must not be a standard.
    try std.testing.expectEqual(null, std.enums.fromInt(CStandard, 0));
    try std.testing.expectEqual(null, std.enums.fromInt(CppStandard, 0));
}

test "target and optimization values match build.h" {
    const c = @import("build_h");
    inline for (.{ description.Arch, description.Os, description.Abi, description.Optimization }, .{
        "WELD_ARCH_", "WELD_OS_", "WELD_ABI_", "WELD_OPTIMIZATION_",
    }) |E, prefix| {
        try std.testing.expectEqual(0, @backingInt(E.unset));
        inline for (comptime std.meta.fieldNames(E)[1..]) |name| {
            const suffix = comptime blk: {
                if (E == description.Optimization) break :blk name;
                var buf: [name.len]u8 = undefined;
                _ = std.ascii.upperString(&buf, name);
                break :blk buf;
            };
            try std.testing.expectEqual(@field(c, prefix ++ suffix), @backingInt(@field(E, name)));
        }
    }
}

test "compiler flags: reject options owned by weld, including joined values" {
    for ([_][]const u8{
        "-target",            "--target",        "--target=x86_64-linux", "-std=c99",          "--std=c++20",                "-ansi",
        "-O",                 "-O0",             "-O3",                   "-Og",               "-Os",                        "-Oz",
        "-Ofast",             "-x",              "-xc++",                 "-c",                "-S",                         "-E",
        "-fsyntax-only",      "-emit-llvm",      "-o",                    "-oapp.o",           "--output=app.o",             "-M",
        "-MM",                "-MD",             "-MMD",                  "-MF",               "-MFapp.d",                   "-MTapp",
        "-MQapp",             "-MJapp.json",     "-MG",                   "-MP",               "-MV",                        "--write-dependencies",
        "--",                 "@flags.rsp",      "-I",                    "-Ivendor",          "--include-directory=vendor", "-arch",
        "-m32",               "-m64",            "-Xclang",               "-Xclang=-ast-dump", "-Xpreprocessor",             "-Wp,-MD,other.d",
        "--config=flags.cfg", "-###",            "--help",                "--version",         "-dumpmachine",               "-dumpversion",
        "-print-search-dirs", "--print-targets", "-save-temps",           "-save-temps=obj",   "--analyze",                  "-emit-ast",
        "-fdriver-only",
    }) |flag| {
        try std.testing.expect(flagConflict(flag) != null);
    }
}

test "compiler flags: leave other options and their arguments alone" {
    for ([_][]const u8{
        "-Wall",    "-Wextra",               "-Werror",  "-fPIC",    "-mcpu=native", "-march=armv8-a",
        "-isystem", "my headers",            "-include", "config.h", "-DNAME=a;b",   "-DOPT=-O3",
        "-openmp",  "-object-file-name=app", "-unknown", "-iquote",  "-idirafter",   "-fsanitize=address",
    }) |flag| {
        try std.testing.expect(flagConflict(flag) == null);
    }
}
