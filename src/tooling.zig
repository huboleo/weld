const std = @import("std");
const builtin = @import("builtin");
const context = @import("context.zig");
const Context = context.Context;
const Home = @import("Home.zig");
const Zig = @import("Zig.zig");

const Tool = enum { zig, clangd, @"clang-tidy", @"clang-format" };

const Command = union(enum) {
    install: Tool,
    check: ?Tool,
};

pub fn run(ctx: Context, args: []const [:0]const u8) !void {
    const cmd = parseCommand(args) orelse {
        try ctx.err.print("Invalid arguments. Example usage:\n{s}", .{usage});
        return error.AlreadyReported;
    };

    switch (cmd) {
        .install => |tool| {
            switch (tool) {
                .zig => {
                    const home = try Home.resolve(ctx);
                    const zig = try Zig.init(ctx.arena, home, Zig.default_release);
                    if (try ensureZigIsInstalled(ctx, zig)) {
                        try ctx.out.print("installed Zig {s} into {s}\n", .{ zig.release.version, zig.dir });
                    } else {
                        try ctx.out.print("Zig {s} is already installed in {s}\n", .{ zig.release.version, zig.dir });
                    }
                },
                else => {
                    try ctx.err.print("installing other tools not supported yet\n", .{});
                    return error.AlreadyReported;
                },
            }
        },
        .check => |tool| {
            const t = tool orelse {
                try ctx.err.print("weld tooling check is not implemented yet\n", .{});
                return error.AlreadyReported;
            };
            switch (t) {
                .zig => {
                    const zig = try findInstalledZig(ctx) orelse {
                        try ctx.err.print("Zig {s} is not installed, run weld tooling install zig\n", .{Zig.default_release.version});
                        return error.AlreadyReported;
                    };
                    try ctx.out.print("{s}\n", .{zig.exe});
                },
                else => {
                    try ctx.err.print("check for other tools not implemented yet\n", .{});
                    return error.AlreadyReported;
                },
            }
        },
    }
}

const usage =
    \\weld tooling <action> [tool]
    \\
    \\actions:
    \\  install <tool>  Install a tool into weld's home
    \\  check [tool]    Print where a tool is installed
    \\
    \\tools: zig (clangd, clang-tidy and clang-format aren't supported yet)
    \\
;

fn parseCommand(args: []const [:0]const u8) ?Command {
    if (args.len == 0 or args.len > 2) return null;

    const action = std.meta.stringToEnum(std.meta.Tag(Command), args[0]) orelse return null;
    const tool: ?Tool = if (args.len == 2)
        std.meta.stringToEnum(Tool, args[1]) orelse return null
    else
        null;

    return switch (action) {
        .install => .{ .install = tool orelse return null },
        .check => .{ .check = tool },
    };
}

const archive_extension = if (builtin.os.tag == .windows) ".zip" else ".tar.xz";
comptime {
    const default_archive = std.fs.path.basename(Zig.default_release.tarball);
    if (!std.mem.endsWith(u8, default_archive, archive_extension)) {
        @compileError("expected a " ++ archive_extension ++ " archive, got " ++ default_archive);
    }
}

/// The default Zig if it's installed. Uses Home.find, so asking never creates weld's home: without
/// a home, Zig isn't installed either.
fn findInstalledZig(ctx: Context) !?Zig {
    const home = try Home.find(ctx) orelse return null;
    const zig = try Zig.init(ctx.arena, home, Zig.default_release);
    return if (try context.fileExists(ctx, zig.exe)) zig else null;
}

/// Installs `zig` unless it's already there, and returns whether it did. Commands that run Zig
/// call this first, so the code after it can use zig.exe without checking.
pub fn ensureZigIsInstalled(ctx: Context, zig: Zig) !bool {
    if (try context.fileExists(ctx, zig.exe)) return false;

    // So two welds don't download and extract into the same files at once.
    const lock = try context.lockInstall(ctx, zig.dir, "Zig");
    defer lock.close(ctx.io);
    // Another weld may have installed it while this one waited for the lock.
    if (try context.fileExists(ctx, zig.exe)) return false;

    try installZig(ctx, zig);
    return true;
}

/// Downloads and extracts zig.release into zig.dir. It doesn't check whether it's already
/// installed: see ensureZigIsInstalled.
fn installZig(ctx: Context, zig: Zig) !void {
    // zig.dir is always <home>/zig/<version>, so it has a parent folder.
    var zig_dir = try ctx.cwd.createDirPathOpen(ctx.io, std.fs.path.dirname(zig.dir).?, .{});
    defer zig_dir.close(ctx.io);

    // The downloaded archive's own name, e.g. zig-aarch64-macos-0.17.1.tar.xz.
    const archive_name = std.fs.path.basename(zig.release.tarball);

    // To stderr: it has no buffer, so the line shows up before the download starts.
    try ctx.err.print("downloading {s}...\n", .{zig.release.tarball});

    // TODO: add the URL of the manual installation guide to both messages once the documentation
    // exists.
    download(ctx, zig_dir, archive_name, zig.release.tarball, zig.release.shasum) catch |err| {
        switch (err) {
            error.ChecksumMismatch => try ctx.err.print(
                "the downloaded {s} isn't the file weld expects (its checksum doesn't match), so it was deleted. Try again with 'weld tooling install zig', or install Zig by hand following the manual installation guide\n",
                .{archive_name},
            ),
            else => try ctx.err.print(
                "couldn't download {s}: {t}. Try again with 'weld tooling install zig', or install Zig by hand following the manual installation guide\n",
                .{ zig.release.tarball, err },
            ),
        }
        return error.AlreadyReported;
    };

    defer zig_dir.deleteFile(ctx.io, archive_name) catch {};

    // Left over if an earlier install crashed halfway, so it's removed before starting again.
    const tmp_name = try std.mem.concat(ctx.arena, u8, &.{ zig.release.version, ".tmp" });
    zig_dir.deleteTree(ctx.io, tmp_name) catch {};
    var tmp_dir = try zig_dir.createDirPathOpen(ctx.io, tmp_name, .{});
    defer {
        tmp_dir.close(ctx.io);
        zig_dir.deleteTree(ctx.io, tmp_name) catch {};
    }

    const archive = try zig_dir.openFile(ctx.io, archive_name, .{});
    defer archive.close(ctx.io);

    if (builtin.os.tag == .windows) {
        try extractZip(ctx, archive, tmp_dir);
    } else {
        try extractTarXz(ctx, archive, tmp_dir);
    }

    // The archive holds one folder named like the archive itself. Renaming it is the last step,
    // so the version folder only appears once everything is extracted.
    const top_folder = archive_name[0 .. archive_name.len - archive_extension.len];
    try std.Io.Dir.rename(tmp_dir, top_folder, zig_dir, zig.release.version, ctx.io);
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

test "ensureZigIsInstalled: does nothing when this Zig version is already installed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    const zig = Zig.fake_for_tests;

    // fake_for_tests is a relative path, so the fake executable lands inside tmp. It makes the
    // version folder non-empty: if installZig ran anyway, its final rename onto this folder
    // would fail.
    try tmp.dir.createDirPath(std.testing.io, zig.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = zig.exe, .data = "installed" });

    try std.testing.expect(!try ensureZigIsInstalled(ctx, zig));

    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("installed", try tmp.dir.readFile(std.testing.io, zig.exe, &buffer));
    try std.testing.expectEqualStrings("", output.written());
}

test "parseCommand: valid arguments" {
    try std.testing.expectEqual(@as(?Command, .{ .install = .zig }), parseCommand(&.{ "install", "zig" }));
    try std.testing.expectEqual(@as(?Command, .{ .check = null }), parseCommand(&.{"check"}));
    try std.testing.expectEqual(@as(?Command, .{ .check = .@"clang-tidy" }), parseCommand(&.{ "check", "clang-tidy" }));
}

test "parseCommand: invalid arguments" {
    try std.testing.expect(parseCommand(&.{}) == null);
    try std.testing.expect(parseCommand(&.{"remove"}) == null);
    try std.testing.expect(parseCommand(&.{"install"}) == null);
    try std.testing.expect(parseCommand(&.{ "install", "gcc" }) == null);
    try std.testing.expect(parseCommand(&.{ "check", "zig", "extra" }) == null);
}

test "run: invalid arguments print the usage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const ctx = context.testContext(tmp.dir, &output.writer);

    try std.testing.expectError(error.AlreadyReported, run(ctx, &.{"install"}));
    try std.testing.expect(std.mem.endsWith(u8, output.written(), usage));
}

// The run tests below resolve weld's home themselves, from WELD_HOME = Home.for_tests.dir. It's
// relative to ctx.cwd, the test's tmp folder, so the home they resolve is the same folder as
// Home.for_tests, and Zig.fake_for_tests is where they look for Zig.

test "run: check zig without Zig installed is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", Home.for_tests.dir);
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;

    try std.testing.expectError(error.AlreadyReported, run(ctx, &.{ "check", "zig" }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "weld tooling install zig") != null);
    // Only asking: weld's home wasn't created.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, Home.for_tests.dir, .{}));
}

test "run: check zig prints where Zig is installed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", Home.for_tests.dir);
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;

    try tmp.dir.createDirPath(std.testing.io, Zig.fake_for_tests.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = Zig.fake_for_tests.exe, .data = "installed" });

    try run(ctx, &.{ "check", "zig" });
    // The resolved home is absolute, so the printed path is the absolute form of the fake one.
    const printed = std.mem.trimEnd(u8, output.written(), "\n");
    try std.testing.expect(std.fs.path.isAbsolute(printed));
    try std.testing.expect(std.mem.endsWith(u8, printed, std.fs.path.sep_str ++ Zig.fake_for_tests.exe));
}

test "run: install zig when it's already installed says so and downloads nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", Home.for_tests.dir);
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;

    try tmp.dir.createDirPath(std.testing.io, Zig.fake_for_tests.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = Zig.fake_for_tests.exe, .data = "installed" });

    try run(ctx, &.{ "install", "zig" });
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "Zig " ++ Zig.default_release.version ++ " is already installed in "));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "downloading") == null);
}
