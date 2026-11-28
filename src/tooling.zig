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

/// Extracts a .tar.xz archive into `dest`, keeping the executable bit of files.
fn extractTarXz(ctx: Context, archive: std.Io.File, dest: std.Io.Dir) !void {
    var file_buffer: [64 * 1024]u8 = undefined;
    var file_reader = archive.reader(ctx.io, &file_buffer);

    // xz needs a dictionary of up to a few MB: it grows this empty buffer with the allocator
    // as needed, and deinit frees it.
    var xz = try std.compress.xz.Decompress.init(&file_reader.interface, ctx.arena, &.{});
    defer xz.deinit();

    try std.tar.extract(ctx.io, dest, &xz.reader, .{});
}

/// Extracts a .zip archive into `dest`. It takes the File.Reader itself, not a stream, because
/// a zip's table of contents is at the end of the file.
fn extractZip(ctx: Context, archive: std.Io.File, dest: std.Io.Dir) !void {
    var file_buffer: [64 * 1024]u8 = undefined;
    var file_reader = archive.reader(ctx.io, &file_buffer);

    try std.zip.extract(dest, &file_reader, .{});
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

// Both fixtures hold the same files: top/tool (executable) and top/lib/data.txt. They were made
// with `COPYFILE_DISABLE=1 tar --no-mac-metadata -cJf` and `zip -rX`, so there are no macOS
// ._ files in them.
const fixture_tar_xz = @embedFile("fixtures/archive.tar.xz");
const fixture_zip = @embedFile("fixtures/archive.zip");

/// Writes an archive into `dir` and opens it, so it can be extracted like a downloaded one.
fn openFixture(dir: std.Io.Dir, bytes: []const u8) !std.Io.File {
    try dir.writeFile(std.testing.io, .{ .sub_path = "archive", .data = bytes });
    return dir.openFile(std.testing.io, "archive", .{});
}

/// Checks that `dir` holds the files of the fixtures.
fn expectFixtureFiles(dir: std.Io.Dir) !void {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("#!/bin/sh\necho tool\n", try dir.readFile(std.testing.io, "top/tool", &buffer));
    try std.testing.expectEqualStrings("data\n", try dir.readFile(std.testing.io, "top/lib/data.txt", &buffer));
}

test "extractTarXz: extracts every file and keeps the executable bit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const ctx = context.testContext(tmp.dir, &output.writer);

    const archive = try openFixture(tmp.dir, fixture_tar_xz);
    defer archive.close(std.testing.io);
    try extractTarXz(ctx, archive, tmp.dir);

    try expectFixtureFiles(tmp.dir);
    // Without the executable bit, the extracted zig couldn't be run. Windows has no such bit.
    if (std.Io.File.Permissions.has_executable_bit) {
        const stat = try tmp.dir.statFile(std.testing.io, "top/tool", .{});
        try std.testing.expect(stat.permissions.toMode() & 0o100 != 0);
    }
}

test "extractTarXz: an archive that isn't .tar.xz is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const ctx = context.testContext(tmp.dir, &output.writer);

    const archive = try openFixture(tmp.dir, fixture_zip);
    defer archive.close(std.testing.io);
    try std.testing.expectError(error.NotXzStream, extractTarXz(ctx, archive, tmp.dir));
}

test "extractZip: extracts every file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const ctx = context.testContext(tmp.dir, &output.writer);

    const archive = try openFixture(tmp.dir, fixture_zip);
    defer archive.close(std.testing.io);
    try extractZip(ctx, archive, tmp.dir);

    try expectFixtureFiles(tmp.dir);
}
