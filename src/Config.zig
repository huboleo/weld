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
        else => return err,
    };

    if (content.len > max_buffer_size) return error.ConfigFileTooLarge;

    return parse(content);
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
fn parse(file_content: []const u8) error{InvalidConfig}!Config {
    var lines = std.mem.splitScalar(u8, file_content, '\n');

    var conf: Config = .{};

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, &std.ascii.whitespace);

        if (line.len == 0 or line[0] == '#') continue;

        const raw_key, const raw_value = std.mem.cutScalar(u8, line, '=') orelse return error.InvalidConfig;

        const key = std.mem.trim(u8, raw_key, &std.ascii.whitespace);
        const value = std.mem.trim(u8, raw_value, &std.ascii.whitespace);

        const enabled = if (std.mem.eql(u8, value, "true"))
            true
        else if (std.mem.eql(u8, value, "false"))
            false
        else
            return error.InvalidConfig;

        const option = std.meta.stringToEnum(Key, key) orelse return error.InvalidConfig;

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
    const defaults = try parse("");
    try testing.expect(defaults.clangd and defaults.clang_tidy and defaults.clang_format);

    const config = try parse("  # tools\r\n\r\n\tclangd = false \r\nclang-format=false\r\nclang-format = true");
    try testing.expectEqualDeep(Config{ .clangd = false }, config);
    try testing.expectEqualDeep(Config{ .clang_format = false }, try parse("clang-format=false"));
}

test "parse: malformed lines, unknown keys and invalid values are errors" {
    for ([_][]const u8{
        "clangd",
        "clangd =\nfalse",
        "clangd = true=false",
        "clangd = False",
        "clangd = false\nunknown = true",
    }) |input| {
        try testing.expectError(error.InvalidConfig, parse(input));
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
    try testing.expectError(error.ConfigFileTooLarge, load(ctx));
}
