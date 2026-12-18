//! User preferences shared by all weld projects.
//! All tools are enabled by default.

const std = @import("std");
const context = @import("context.zig");
const builtin = @import("builtin");

const Context = context.Context;
const config_file_path = "weld" ++ std.fs.path.sep_str ++ "config";

const Config = @This();

clangd: bool = true,
clang_tidy: bool = true,
clang_format: bool = true,

/// Loads the user's configuration. Missing settings keep their defaults.
/// If the file is missing, empty or its location can't be determined,
/// all tools remain enabled.
pub fn load(ctx: Context) !Config {
    const config_path = try configPath(ctx) orelse return .{};

    const max_buffer_size = 4096;
    // buffer has a size max_buffer_size + 1 to know if config file is bigger than buffer.
    // Zig's readFile silently drops the rest of the file if buffer is full, so this information will be lost.
    var buffer: [max_buffer_size + 1]u8 = undefined;

    const content = ctx.cwd.readFile(ctx.io, config_path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.Canceled => return err,
        else => {
            const reason = switch (err) {
                error.AccessDenied, error.PermissionDenied => "permission denied",
                error.IsDir => "expected a file, found a directory",
                error.NotDir => "a parent path is not a directory",
                else => @errorName(err),
            };
            try ctx.err.print("{s}: can't read config file ({s})\n", .{ config_path, reason });
            return error.AlreadyReported;
        },
    };

    if (content.len > max_buffer_size) {
        try ctx.err.print("{s}: config file exceeds the {d}-byte limit\n", .{ config_path, max_buffer_size });
        return error.AlreadyReported;
    }

    return parse(ctx, config_path, content);
}

const Key = enum {
    clangd,
    @"clang-tidy",
    @"clang-format",
};

/// Parses config file, which is in a key value pairs format.
/// Each line contains a key and a boolean value (true or false).
/// Empty lines and lines starting with # are ignored.
/// If a key appears more than once, its last value wins.
/// Example:
/// clangd = false
/// #This is a comment
/// clang-tidy = true
fn parse(ctx: Context, path: []const u8, file_content: []const u8) !Config {
    var lines = std.mem.splitScalar(u8, file_content, '\n');
    var line_number: u32 = 0;

    var conf: Config = .{};

    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = std.mem.trim(u8, raw_line, &std.ascii.whitespace);

        if (line.len == 0 or line[0] == '#') continue;

        const raw_key, const raw_value = std.mem.cutScalar(u8, line, '=') orelse {
            try ctx.err.print("{s}:{d}: expected '=' after the setting name\n", .{ path, line_number });
            return error.AlreadyReported;
        };

        const key = std.mem.trim(u8, raw_key, &std.ascii.whitespace);
        const value = std.mem.trim(u8, raw_value, &std.ascii.whitespace);

        if (key.len == 0) {
            try ctx.err.print("{s}:{d}: missing setting name before '='\n", .{ path, line_number });
            return error.AlreadyReported;
        }
        const option = std.meta.stringToEnum(Key, key) orelse {
            try ctx.err.print("{s}:{d}: unknown setting \"{f}\". Use clangd, clang-format or clang-tidy\n", .{
                path, line_number, std.zig.fmtString(key),
            });
            return error.AlreadyReported;
        };

        const enabled = if (std.mem.eql(u8, value, "true"))
            true
        else if (std.mem.eql(u8, value, "false"))
            false
        else {
            try ctx.err.print("{s}:{d}: expected true or false for '{s}', found \"{f}\"\n", .{
                path, line_number, key, std.zig.fmtString(value),
            });
            return error.AlreadyReported;
        };

        switch (option) {
            .clangd => conf.clangd = enabled,
            .@"clang-tidy" => conf.clang_tidy = enabled,
            .@"clang-format" => conf.clang_format = enabled,
        }
    }

    return conf;
}

/// Finds the user's config file location. Returns null if the required
/// environment variables are missing or empty.
/// Windows: %AppData%\weld\config
/// Linux and MacOS: $XDG_CONFIG_HOME/weld/config when env variable is set, ~/.config/weld/config otherwise.
fn configPath(ctx: Context) !?[]const u8 {
    switch (builtin.os.tag) {
        .windows => {
            const appdata = ctx.environ.get("APPDATA") orelse return null;
            if (appdata.len == 0) return null;

            return try std.fs.path.join(ctx.arena, &.{ appdata, config_file_path });
        },
        else => {
            if (ctx.environ.get("XDG_CONFIG_HOME")) |config_home| {
                // XDG requires relative paths to be ignored.
                if (std.fs.path.isAbsolute(config_home)) return try std.fs.path.join(ctx.arena, &.{ config_home, config_file_path });
            }

            const home = ctx.environ.get("HOME") orelse return null;
            if (home.len == 0) return null;

            return try std.fs.path.join(ctx.arena, &.{
                home,
                ".config",
                config_file_path,
            });
        },
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "parse: omitted tools stay enabled and the last value wins" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();

    const defaults = try parse(ctx, "config", "");
    try testing.expect(defaults.clangd and defaults.clang_tidy and defaults.clang_format);

    const config = try parse(ctx, "config", "  # tools\r\n\r\n\tclangd = false \r\nclang-format=false\r\nclang-format = true");
    try testing.expectEqualDeep(Config{ .clangd = false }, config);
    try testing.expectEqualDeep(Config{ .clang_format = false }, try parse(ctx, "config", "clang-format=false"));
}

test "parse: reports the file, line and reason for the first error" {
    var t: context.TestContext = .init();
    defer t.deinit();
    const ctx = t.context();

    const cases = [_][2][]const u8{
        .{ "clangd", "expected '=' after the setting name" },
        .{ "=true", "missing setting name before '='" },
        .{ "unknown = true", "unknown setting \"unknown\". Use clangd, clang-format or clang-tidy" },
        .{ "clangd =\nfalse", "expected true or false for 'clangd', found \"\"" },
        .{ "clangd = true=false", "expected true or false for 'clangd', found \"true=false\"" },
        .{ "clangd = False", "expected true or false for 'clangd', found \"False\"" },
    };
    inline for (cases) |case| {
        t.output.clearRetainingCapacity();
        const input = "# tools\r\n\r\nclang-tidy = false\r\n" ++ case[0];
        try testing.expectError(error.AlreadyReported, parse(ctx, "my-config", input));
        try testing.expectEqualStrings("my-config:4: " ++ case[1] ++ "\n", t.output.written());
    }
}

test "configPath: uses APPDATA on Windows and absolute XDG_CONFIG_HOME or HOME elsewhere" {
    var t: context.TestContext = .init();
    defer t.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var ctx = t.context();
    ctx.environ = &env;

    try testing.expectEqualDeep(Config{}, try load(ctx));
    try env.put(if (builtin.os.tag == .windows) "APPDATA" else "HOME", "");
    try testing.expect((try configPath(ctx)) == null);

    if (builtin.os.tag == .windows) {
        try env.put("APPDATA", "C:\\Users\\me\\AppData\\Roaming");
        try testing.expectEqualStrings("C:\\Users\\me\\AppData\\Roaming\\weld\\config", (try configPath(ctx)).?);
    } else {
        try env.put("HOME", "/home/me");
        try testing.expectEqualStrings("/home/me/.config/weld/config", (try configPath(ctx)).?);
        for ([_][]const u8{ "", "relative" }) |dir| {
            try env.put("XDG_CONFIG_HOME", dir);
            try testing.expectEqualStrings("/home/me/.config/weld/config", (try configPath(ctx)).?);
        }
        try env.put("XDG_CONFIG_HOME", "/settings");
        try testing.expectEqualStrings("/settings/weld/config", (try configPath(ctx)).?);
    }
}

test "load: missing file uses defaults, accepts 4096 bytes and rejects 4097" {
    var t: context.TestContext = .init();
    defer t.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var ctx = t.context();
    ctx.environ = &env;
    const dir = try ctx.cwd.realPathFileAlloc(ctx.io, ".", ctx.arena);
    try env.put(if (builtin.os.tag == .windows) "APPDATA" else "XDG_CONFIG_HOME", dir);

    try testing.expectEqualDeep(Config{}, try load(ctx));
    try ctx.cwd.createDirPath(ctx.io, "weld");

    // Put the setting at the end so a short read can't pass the test.
    var bytes: [4097]u8 = @splat(' ');
    const setting = "clang-tidy=false";
    @memcpy(bytes[4096 - setting.len .. 4096], setting);
    try ctx.cwd.writeFile(ctx.io, .{ .sub_path = "weld/config", .data = bytes[0..4096] });
    try testing.expectEqualDeep(Config{ .clang_tidy = false }, try load(ctx));

    try ctx.cwd.writeFile(ctx.io, .{ .sub_path = "weld/config", .data = &bytes });
    try testing.expectError(error.AlreadyReported, load(ctx));
    const path = try std.fs.path.join(ctx.arena, &.{ dir, "weld", "config" });
    const expected = try std.fmt.allocPrint(ctx.arena, "{s}: config file exceeds the 4096-byte limit\n", .{path});
    try testing.expectEqualStrings(expected, t.output.written());
}
