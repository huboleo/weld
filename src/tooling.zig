const std = @import("std");
const zig_release = @import("zig_release");
const builtin = @import("builtin");
const context = @import("context.zig");
const Context = context.Context;

pub fn weldHome(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("WELD_HOME")) |weld_home| {
        if (weld_home.len > 0) return weld_home;
    }

    switch (builtin.os.tag) {
        .macos => {
            const home = environ.get("HOME") orelse return error.HomeNotFound;
            if (home.len == 0) return error.HomeNotFound;

            return std.fs.path.join(arena, &.{ home, "Library", "Application Support", "weld" });
        },
        .windows => {
            const localappdata = environ.get("LOCALAPPDATA") orelse return error.HomeNotFound;
            if (localappdata.len == 0) return error.HomeNotFound;

            return std.fs.path.join(arena, &.{ localappdata, "weld" });
        },
        else => {
            if (environ.get("XDG_DATA_HOME")) |data_home| {
                if (data_home.len > 0) return std.fs.path.join(arena, &.{ data_home, "weld" });
            }

            const home = environ.get("HOME") orelse return error.HomeNotFound;
            if (home.len == 0) return error.HomeNotFound;

            return std.fs.path.join(arena, &.{
                home,
                ".local",
                "share",
                "weld",
            });
        },
    }
}

fn download(ctx: Context, dir: std.Io.Dir, file_name: []const u8, url: []const u8, shasum: []const u8) !void {
    const file = try dir.createFile(ctx.io, file_name, .{});
    defer file.close(ctx.io);
    errdefer dir.deleteFile(ctx.io, file_name) catch {};

    var file_buffer: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(ctx.io, &file_buffer);
    var hashed = file_writer.interface.hashed(std.crypto.hash.sha2.Sha256.init(.{}), &.{});

    var client: std.http.Client = .{ .allocator = ctx.arena, .io = ctx.io };
    defer client.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &hashed.writer,
    });

    if (result.status != .ok) return error.DownloadFailed;

    try hashed.writer.flush();
    try file_writer.interface.flush();

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hashed.hasher.final(&digest);

    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, shasum)) return error.ChecksumMismatch;
}

/// What weldHome gives on the OS the tests run on, with HOME and LOCALAPPDATA from testEnviron.
const test_os_folder = switch (builtin.os.tag) {
    .macos => "/home/me/Library/Application Support/weld",
    .windows => "C:\\Users\\me\\AppData\\Local\\weld",
    else => "/home/me/.local/share/weld",
};

/// An environment with the home variables of every OS, so the same test works on all of them.
fn testEnviron() !std.process.Environ.Map {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    errdefer environ.deinit();
    try environ.put("HOME", "/home/me");
    try environ.put("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local");
    return environ;
}

test "weldHome: the folder of this OS" {
    var environ = try testEnviron();
    defer environ.deinit();

    const home = try weldHome(std.testing.allocator, &environ);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings(test_os_folder, home);
}

test "weldHome: WELD_HOME wins over the folder of the OS" {
    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("WELD_HOME", "/opt/weld");

    // Returned as it is, not allocated, so there's nothing to free.
    try std.testing.expectEqualStrings("/opt/weld", try weldHome(std.testing.allocator, &environ));
}

test "weldHome: an empty WELD_HOME counts as not set" {
    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("WELD_HOME", "");

    const home = try weldHome(std.testing.allocator, &environ);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings(test_os_folder, home);
}

test "weldHome: XDG_DATA_HOME comes first on Linux and the BSDs" {
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) return error.SkipZigTest;

    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("XDG_DATA_HOME", "/data");

    const home = try weldHome(std.testing.allocator, &environ);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings("/data/weld", home);
}

test "weldHome: an error when the variable it needs is missing" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();

    try std.testing.expectError(error.HomeNotFound, weldHome(std.testing.allocator, &environ));
}

/// sha256("hello"), for the download tests.
const hello_shasum = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

/// Answers one HTTP request with `status` and `body`. Runs on its own thread, so the test can
/// download from it.
fn serveOnce(server: *std.Io.net.Server, status: std.http.Status, body: []const u8) void {
    const io = std.testing.io;
    const stream = server.accept(io) catch return;
    defer stream.close(io);

    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);

    var http_server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = http_server.receiveHead() catch return;
    request.respond(body, .{ .status = status, .keep_alive = false }) catch return;
}

/// Downloads `body` into `dir/file` from a local server that answers with `status`, so the tests
/// don't need the internet.
fn downloadFromTestServer(dir: std.Io.Dir, status: std.http.Status, body: []const u8, shasum: []const u8) !void {
    const io = std.testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    const thread = try std.Thread.spawn(.{}, serveOnce, .{ &server, status, body });
    defer thread.join();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var output: std.Io.Writer.Allocating = .init(arena.allocator());
    var ctx = context.testContext(dir, &output.writer);
    ctx.arena = arena.allocator();

    // Port 0 above lets the OS pick a free port; this is the one it picked.
    const url = try std.fmt.allocPrint(ctx.arena, "http://127.0.0.1:{d}/file", .{server.socket.address.getPort()});
    try download(ctx, dir, "file", url, shasum);
}

test "download: saves the file when the hash matches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try downloadFromTestServer(tmp.dir, .ok, "hello", hello_shasum);

    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hello", try tmp.dir.readFile(std.testing.io, "file", &buffer));
}

test "download: a wrong hash deletes the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.ChecksumMismatch, downloadFromTestServer(tmp.dir, .ok, "hellO", hello_shasum));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "file", .{}));
}

test "download: an HTTP error deletes the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.DownloadFailed, downloadFromTestServer(tmp.dir, .not_found, "hello", hello_shasum));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "file", .{}));
}
