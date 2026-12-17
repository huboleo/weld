const std = @import("std");
const context = @import("context.zig");
const builtin = @import("builtin");
const description = @import("description");
const serialize = @import("serialize");
const Context = context.Context;
const Description = description.Description;
const Home = @import("Home.zig");
const Manifest = @import("Manifest.zig");
const Zig = @import("Zig.zig");
const Project = @import("Project.zig");
const Language = Project.Language;

const runtime_lib = @embedFile("libweld_runtime.a");
const build_h = @embedFile("weld/build.h");
const build_hpp = @embedFile("weld/build.hpp");

// The runtime's files, relative to home.runtime_dir (see ensureRuntimeIsInstalled).
// The include folder is passed as -isystem, not -I: the headers are weld's, so like a system
// header they get no warnings or clang-tidy hints in the user's project.
const runtime_include_sub_path = "include";
const runtime_lib_sub_path = "lib/libweld_runtime.a";

/// Every file of the runtime with its contents, so ensureRuntimeIsInstalled writes them in one loop. The
/// sub-paths must match runtime_files in build.zig, which hashes them into runtime_dir's name.
const runtime_files = [_]struct { sub_path: []const u8, data: []const u8 }{
    // include/weld/, so <weld/build.h> resolves.
    .{ .sub_path = runtime_include_sub_path ++ "/weld/build.h", .data = build_h },
    .{ .sub_path = runtime_include_sub_path ++ "/weld/build.hpp", .data = build_hpp },
    .{ .sub_path = runtime_lib_sub_path, .data = runtime_lib },
};

/// The runtime's files can't be changed by accident: clangd's "go to definition" opens them, and
/// the editor warns before an edit. Computed at compile time.
const read_only: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    // std's setReadOnly doesn't compile for Windows in Zig 0.17.1 (it uses a constant that no
    // longer exists), so the attribute is set directly.
    @fromBackingInt(@intCast(@as(std.os.windows.DWORD, @bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true }))))
else
    std.Io.File.Permissions.default_file.setReadOnly(true);

/// Whether `permissions` are read-only, for the tests. `readOnly` has the same Windows bug as
/// `setReadOnly`.
fn isReadOnly(permissions: std.Io.File.Permissions) bool {
    return if (builtin.os.tag == .windows) permissions.toAttributes().READONLY else permissions.readOnly();
}

// The project's own files, in its out_dir.
const runner_name = "build-runner" ++ builtin.target.exeFileExt();
const description_name = "description";
// The headers the build script included, written by the compiler (-MMD) for the next run's
// fingerprint. System and -isystem headers are left out: the Zig version and runtime hash cover them.
const depfile_name = "build-runner.d";
// What the build runner was built from, so the next run can tell whether anything changed.
const manifest_name = "manifest";
// Locked while weld writes the files above, so two welds in one project take turns.
const lock_name = "lock";

// What differs between a C and a C++ build script. init needs every language, so a new one
// can't be forgotten.
const script_names = std.EnumArray(Language, []const u8).init(.{ .c = "build.c", .@"c++" = "build.cpp" });
const script_stds = std.EnumArray(Language, []const u8).init(.{ .c = "-std=gnu17", .@"c++" = "-std=c++23" });
const zig_drivers = std.EnumArray(Language, []const u8).init(.{ .c = "cc", .@"c++" = "c++" });
const clang_drivers = std.EnumArray(Language, []const u8).init(.{ .c = "clang", .@"c++" = "clang++" });

/// Runs the project's build script, compiled by `zig` against the runtime in `home`, and returns
/// what it declared. If nothing changed since the last run, the saved description is returned.
pub fn describe(ctx: Context, home: Home, zig: Zig, project: Project) !Description {
    const lock_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, lock_name });
    const lock = try context.lockFile(ctx, project.dir, lock_path, "running the build script");
    defer lock.close(ctx.io);

    // Before the check below: clangd reads the runtime's headers, even when nothing is compiled.
    try ensureRuntimeIsInstalled(ctx, home);

    const argv = try runnerArgv(ctx, home, zig, project);
    const inputs_hash = Manifest.hashCommand(argv);
    if (try savedDescription(ctx, project, inputs_hash)) |desc| return desc;

    // Invalidate the cache first. A script can exit successfully without writing a description.
    for ([_][]const u8{ manifest_name, description_name }) |name| {
        const path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, name });
        project.dir.deleteFile(ctx.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    const build_start = std.Io.Clock.real.now(ctx.io);
    try compileRunner(ctx, project, argv);
    try runRunner(ctx, project);
    const desc = try readDescription(ctx, project);

    try writeManifest(ctx, project, inputs_hash, build_start);
    return desc;
}

/// The description from the last run, or null if the build script has to run again: something
/// changed, or a saved file is missing or damaged.
fn savedDescription(ctx: Context, project: Project, inputs_hash: u64) !?Description {
    var manifest = readSaved(Manifest, ctx, project, manifest_name) catch return null;
    const old_files = manifest.files;

    const runner_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, runner_name });
    const changed = try manifest.findChangedFiles(ctx.arena, ctx.io, project.dir);
    if (!manifest.isUpToDate(runner_path, inputs_hash, changed)) return null;

    const desc = readSaved(Description, ctx, project, description_name) catch return null;

    // Some files were saved again with the same content: store their new timestamps.
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(old_files), std.mem.sliceAsBytes(manifest.files))) {
        const manifest_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, manifest_name });
        try manifest.write(ctx.io, project.dir, manifest_path);
    }
    return desc;
}

/// Writes the embedded runtime into weld's home, read-only, if it isn't there yet. Every project's
/// build script is compiled against it. An existing runtime_dir is left as it is: its name is the
/// hash of exactly these files, so it can't hold a different runtime.
fn ensureRuntimeIsInstalled(ctx: Context, home: Home) !void {
    if (try context.fileExists(ctx, home.runtime_dir)) return;

    // So two welds don't write the same .tmp folder at once.
    const lock = try context.lockInstall(ctx, home.runtime_dir, "weld's runtime");
    defer lock.close(ctx.io);
    // Another weld may have installed it while this one waited for the lock.
    if (try context.fileExists(ctx, home.runtime_dir)) return;

    // Written into a .tmp folder that is renamed last, like the pinned Zig, so runtime_dir only
    // appears once every file is complete. A leftover from a crashed run is removed first.
    const tmp_path = try std.mem.concat(ctx.arena, u8, &.{ home.runtime_dir, ".tmp" });
    ctx.cwd.deleteTree(ctx.io, tmp_path) catch {};
    var tmp_dir = try ctx.cwd.createDirPathOpen(ctx.io, tmp_path, .{});
    defer {
        tmp_dir.close(ctx.io);
        ctx.cwd.deleteTree(ctx.io, tmp_path) catch {};
    }

    for (runtime_files) |file| {
        if (std.fs.path.dirname(file.sub_path)) |dir| try tmp_dir.createDirPath(ctx.io, dir);
        try tmp_dir.writeFile(ctx.io, .{ .sub_path = file.sub_path, .data = file.data });
        try tmp_dir.setFilePermissions(ctx.io, file.sub_path, read_only, .{});
    }

    try std.Io.Dir.rename(ctx.cwd, tmp_path, ctx.cwd, home.runtime_dir, ctx.io);
}

/// The path of a runtime file or folder, from its path relative to home.runtime_dir.
fn runtimePath(ctx: Context, home: Home, sub_path: []const u8) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ home.runtime_dir, sub_path });
}

/// The command that compiles the build script into the build runner.
fn runnerArgv(ctx: Context, home: Home, zig: Zig, project: Project) ![]const []const u8 {
    const runner_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, runner_name });
    const depfile_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, depfile_name });
    const include_dir = try runtimePath(ctx, home, runtime_include_sub_path);
    const lib_path = try runtimePath(ctx, home, runtime_lib_sub_path);
    const lang = project.language;
    // Copied into the arena, because the list itself lives on this function's stack.
    return ctx.arena.dupe([]const u8, &.{
        zig.exe,
        zig_drivers.get(lang),
        "-target",
        Zig.host_target,
        script_stds.get(lang),
        "-isystem",
        include_dir,
        script_names.get(lang),
        lib_path,
        "-o",
        runner_path,
        "-MMD",
        "-MV",
        "-MF",
        depfile_path,
    });
}

/// Compiles the project's build script and links it with the runtime (written by ensureRuntimeIsInstalled) into the build runner.
/// Compiler warnings and errors are shown to the user unchanged.
fn compileRunner(ctx: Context, project: Project, argv: []const []const u8) !void {
    // The compiler doesn't create the runner's folder itself.
    try project.dir.createDirPath(ctx.io, project.out_dir);

    const result = try std.process.run(ctx.arena, ctx.io, .{
        .argv = argv,
        .cwd = context.childCwd(project.dir),
    });

    const failed = !result.term.success();
    if (failed) try ctx.err.writeAll("the build script failed to compile:\n");
    try ctx.err.writeAll(result.stderr);
    if (failed) return error.AlreadyReported;
}

/// The files the build script was compiled from, read from the depfile (`-MMD`): `build.c` and
/// the project's headers it includes. The target, a temp `.o` name, is skipped.
fn depfileInputs(arena: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var inputs: std.ArrayList([]const u8) = .empty;
    var tokenizer: std.Build.Cache.DepTokenizer = .{ .bytes = bytes };
    while (tokenizer.next()) |token| {
        switch (token) {
            .target, .target_must_resolve => {},
            .prereq => |path| try inputs.append(arena, path),
            // A path with escapes, e.g. `my\ headers/util.h`: resolve turns it into `my headers/util.h`.
            .prereq_must_resolve => {
                var path: std.ArrayList(u8) = .empty;
                try token.resolve(arena, &path);
                try inputs.append(arena, path.items);
            },
            else => return error.InvalidDepFile,
        }
    }
    return inputs.items;
}

/// Writes the manifest after a successful build: the build runner, with the files from the depfile
/// as they look now. `inputs_hash` is the hash of the command that compiled it. Nothing is written
/// if a file changed after `build_start`: the runner may be built from its old content.
fn writeManifest(ctx: Context, project: Project, inputs_hash: u64, build_start: std.Io.Timestamp) !void {
    const runner_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, runner_name });
    const depfile_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, depfile_name });
    const manifest_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, manifest_name });

    const depfile = try project.dir.readFileAlloc(ctx.io, depfile_path, ctx.arena, .unlimited);
    const paths = try depfileInputs(ctx.arena, depfile);

    var builder: Manifest.Builder = .{};
    const files = try ctx.arena.alloc(u32, paths.len);
    for (files, paths) |*file, path| {
        file.* = try builder.addFile(ctx.arena, ctx.io, project.dir, path);
        // After addFile, so an edit right before the file was hashed is noticed too.
        const stat = try project.dir.statFile(ctx.io, path, .{});
        if (Manifest.changeTime(stat).nanoseconds >= build_start.nanoseconds) return;
    }
    try builder.addOutput(ctx.arena, runner_path, inputs_hash, files);
    try builder.write(ctx.io, project.dir, manifest_path);
}

/// The build script's command as clangd should see it: the same flags as in compileRunner,
/// without the runtime library and the output, which only matter for linking.
pub fn compileCommand(ctx: Context, home: Home, language: Language) ![]const []const u8 {
    const include_dir = try runtimePath(ctx, home, runtime_include_sub_path);
    // The list holds a runtime value, so it lives on this function's stack: it's copied into the
    // arena before it's returned.
    return ctx.arena.dupe([]const u8, &.{ clang_drivers.get(language), script_stds.get(language), "-isystem", include_dir, "-c", script_names.get(language) });
}

/// Runs the build runner in the project's root, which writes the description into out_dir.
/// The script's own output goes straight to the user's terminal.
fn runRunner(ctx: Context, project: Project) !void {
    const runner_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, runner_name });
    const description_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, description_name });
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ runner_path, "--out", description_path },
        .cwd = context.childCwd(project.dir),
    });

    const term = try child.wait(ctx.io);

    switch (term) {
        .exited => |code| if (code != 0) return error.AlreadyReported,
        .signal => |sig| {
            try ctx.err.print("build script crashed ({t})\n", .{sig});
            return error.AlreadyReported;
        },
        else => {
            try ctx.err.print("build script ended unexpectedly\n", .{});
            return error.AlreadyReported;
        },
    }
}

/// Reads back the description the build runner wrote.
fn readDescription(ctx: Context, project: Project) !Description {
    return readSaved(Description, ctx, project, description_name) catch |err| switch (err) {
        error.FileNotFound => {
            try ctx.err.writeAll("the build script finished without writing a description\n");
            return error.AlreadyReported;
        },
        error.WrongFormat, error.WrongVersion, error.WrongSize, error.EndOfStream, error.InvalidDescription => {
            const description_path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, description_name });
            try ctx.err.print("{s} isn't a description this weld can read ({t})\n", .{ description_path, err });
            return error.AlreadyReported;
        },
        else => return err,
    };
}

/// Reads and checks a file in out_dir. `T` is what it holds: Description or Manifest.
fn readSaved(comptime T: type, ctx: Context, project: Project, name: []const u8) !T {
    const path = try std.fs.path.join(ctx.arena, &.{ project.out_dir, name });
    const file = try project.dir.openFile(ctx.io, path, .{});
    defer file.close(ctx.io);

    // No buffer: `serialize.read` reads straight into the slices it allocates.
    var file_reader = file.reader(ctx.io, &.{});
    const size = try file_reader.getSize();
    return T.read(ctx.arena, &file_reader.interface, size) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        else => return err,
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const testContext = context.testContext;
const TextTarget = description.TextTarget;
// Where Project.forTests puts the project's files, relative to its dir.
const test_runner_path = "weld-out/" ++ runner_name;
const test_description_path = "weld-out/" ++ description_name;
const test_depfile_path = "weld-out/" ++ depfile_name;
const test_manifest_path = "weld-out/" ++ manifest_name;
// The tests that compile a build script use Zig.real_for_tests.

test "ensureRuntimeIsInstalled: writes every file into weld's home, read-only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();

    try ensureRuntimeIsInstalled(ctx, Home.for_tests);

    for (runtime_files) |file| {
        const path = try runtimePath(ctx, Home.for_tests, file.sub_path);
        try testing.expectEqualStrings(file.data, try tmp.dir.readFileAlloc(testing.io, path, ctx.arena, .unlimited));
        try testing.expect(isReadOnly((try tmp.dir.statFile(testing.io, path, .{})).permissions));
    }
    // Every static library (ar archive) starts with this signature.
    try testing.expect(std.mem.startsWith(u8, runtime_lib, "!<arch>\n"));
    // Only the finished folder is left.
    try testing.expect(!try context.fileExists(ctx, try std.mem.concat(ctx.arena, u8, &.{ Home.for_tests.runtime_dir, ".tmp" })));
}

test "ensureRuntimeIsInstalled: an existing runtime folder is left as it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, Home.for_tests.runtime_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = try runtimePath(ctx, Home.for_tests, "marker"), .data = "old" });

    try ensureRuntimeIsInstalled(ctx, Home.for_tests);

    try tmp.dir.access(testing.io, try runtimePath(ctx, Home.for_tests, "marker"), .{});
    try testing.expect(!try context.fileExists(ctx, try runtimePath(ctx, Home.for_tests, runtime_lib_sub_path)));
}

fn compileTestRunner(ctx: Context, language: Language) !void {
    try ensureRuntimeIsInstalled(ctx, Home.for_tests);
    const project = Project.forTests(ctx.cwd, language);
    const argv = try runnerArgv(ctx, Home.for_tests, Zig.real_for_tests, project);

    var targets: usize = 0;
    for (argv, 0..) |arg, i| {
        if (!std.mem.eql(u8, arg, "-target")) continue;
        try testing.expectEqualStrings(Zig.host_target, argv[i + 1]);
        targets += 1;
    }
    try testing.expectEqual(1, targets);

    try compileRunner(ctx, project, argv);
}

test "compileRunner: links a build script with the runtime" {
    // std.process.run allocates the child's output from ctx.arena, so the
    // tests give it a real arena instead of the leak-checking allocator.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = @embedFile("templates/build_exe.c") });

    try compileTestRunner(ctx, .c);

    try testing.expect(try context.fileExists(ctx, test_runner_path));
}

test "compileRunner: the depfile lists the project's headers, not weld's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "shared");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shared/names.h", .data = "#define APP \"app\"\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "build.c",
        .data =
        \\#include <weld/build.h>
        \\#include "shared/names.h"
        \\void build(weld_build* b) { (void)b; }
        ,
    });

    try compileTestRunner(ctx, .c);

    const depfile = try tmp.dir.readFileAlloc(testing.io, test_depfile_path, ctx.arena, .unlimited);
    try testing.expect(std.mem.indexOf(u8, depfile, "shared/names.h") != null);
    try testing.expect(std.mem.indexOf(u8, depfile, "build.h") == null);
    // The compiler's real output reads back as the script and its header.
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "build.c", "shared/names.h" }), try depfileInputs(ctx.arena, depfile));
}

test "compileRunner: a C++ depfile lists build.cpp's headers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "shared");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shared/names.hpp", .data = "#define APP \"app\"\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "build.cpp",
        .data =
        \\#include <weld/build.hpp>
        \\#include "shared/names.hpp"
        \\void build(weld::Build&) {}
        ,
    });

    try compileTestRunner(ctx, .@"c++");

    // Two sources in one command would race for the one depfile, so build.cpp must be the only one.
    const depfile = try tmp.dir.readFileAlloc(testing.io, test_depfile_path, ctx.arena, .unlimited);
    try testing.expect(std.mem.indexOf(u8, depfile, "shared/names.hpp") != null);
}

test "depfileInputs: the prerequisites in order, without the target" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A `\` at the end of a line continues the list on the next one.
    const depfile =
        \\/tmp/build-runner-4f2a.o: build.c src/config.h \
        \\  src/util.h
        \\
    ;

    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "build.c", "src/config.h", "src/util.h" }),
        try depfileInputs(arena.allocator(), depfile),
    );
}

test "depfileInputs: an escaped space is part of the path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "build.c", "my headers/util.h" }),
        try depfileInputs(arena.allocator(), "build.o: build.c my\\ headers/util.h\n"),
    );
}

test "depfileInputs: a target without prerequisites gives none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqual(0, (try depfileInputs(arena.allocator(), "build.o:\n")).len);
}

test "depfileInputs: a broken depfile is an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A target without its `:`, e.g. from a write that was cut off.
    try testing.expectError(error.InvalidDepFile, depfileInputs(arena.allocator(), "build.o"));
}

test "writeManifest: the build runner with the files from its depfile" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();

    // The depfile is written by hand, so the test doesn't have to compile anything.
    try tmp.dir.createDirPath(testing.io, "weld-out");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = "int x = 1;" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "names.h", .data = "int y;" });
    const project = Project.forTests(tmp.dir, .c);

    // The header changed during the build but kept an older mtime.
    const old: std.Io.Timestamp = .fromNanoseconds(1_000_000_000 * std.time.ns_per_s);
    try tmp.dir.setTimestamps(testing.io, "names.h", .{ .modify_timestamp = .{ .new = old } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_depfile_path, .data = "build.o: names.h\n" });
    try writeManifest(ctx, project, 5, old.addDuration(.fromSeconds(1)));
    try testing.expect(!try context.fileExists(ctx, test_manifest_path));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_depfile_path, .data = "build.o: build.c names.h\n" });
    try writeManifest(ctx, project, 5, std.Io.Clock.real.now(testing.io).addDuration(.fromSeconds(1)));
    const manifest = try readSaved(Manifest, ctx, project, manifest_name);

    try testing.expectEqual(2, manifest.files.len);
    try testing.expectEqualStrings("build.c", manifest.files[0].path.slice(manifest.string_bytes));
    try testing.expectEqualStrings("names.h", manifest.files[1].path.slice(manifest.string_bytes));

    try testing.expectEqual(1, manifest.outputs.len);
    const runner = manifest.outputs[0];
    const runner_path = try std.fs.path.join(ctx.arena, &.{ "weld-out", runner_name });
    try testing.expectEqualStrings(runner_path, runner.path.slice(manifest.string_bytes));
    try testing.expectEqual(5, runner.inputs_hash);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, runner.files.slice(manifest.lists));
}

test "compileRunner: a script that doesn't compile shows the compiler's errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = "void build(weld_build* b) { oops }" });

    try testing.expectError(error.AlreadyReported, compileTestRunner(ctx, .c));
    try testing.expect(std.mem.startsWith(u8, output.written(), "the build script failed to compile:\n"));
    try testing.expect(std.mem.indexOf(u8, output.written(), "error:") != null);
}

test "compileRunner: compiles build.cpp as C++23" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "build.cpp",
        .data =
        \\#include <weld/build.hpp>
        \\static_assert(__cplusplus >= 202302L);
        \\void build(weld::Build&) {}
        ,
    });

    try compileTestRunner(ctx, .@"c++");

    try testing.expect(try context.fileExists(ctx, test_runner_path));
}

test "compileRunner: a C++ script that doesn't compile shows the compiler's errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.cpp", .data = "void build(weld::Build& b) { oops }" });

    try testing.expectError(error.AlreadyReported, compileTestRunner(ctx, .@"c++"));
    try testing.expect(std.mem.indexOf(u8, output.written(), "error:") != null);
}

/// Writes `script` as build.c and compiles it into the build runner.
fn prepareRunner(ctx: Context, script: []const u8) !void {
    try ctx.cwd.writeFile(ctx.io, .{ .sub_path = "build.c", .data = script });
    try compileTestRunner(ctx, .c);
}

test "runRunner: a working script writes the description" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try prepareRunner(ctx, @embedFile("templates/build_exe.c"));

    try runRunner(ctx, Project.forTests(tmp.dir, .c));

    const desc = try readDescription(ctx, Project.forTests(tmp.dir, .c));
    try testing.expectEqual(1, desc.targets.len);
    try testing.expectEqual(.executable, desc.targets[0].kind);
}

test "runRunner: a script that fails is reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    // NULL options: the runtime prints why (to the inherited stderr) and exits with 1.
    try prepareRunner(ctx,
        \\#include <weld/build.h>
        \\void build(weld_build* b) { weld_add_executable(b, 0); }
    );

    try testing.expectError(error.AlreadyReported, runRunner(ctx, Project.forTests(tmp.dir, .c)));
}

test "runRunner: a script that crashes is reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    // `volatile` keeps the compiler from optimizing the bad write away.
    try prepareRunner(ctx,
        \\#include <weld/build.h>
        \\void build(weld_build* b) { (void)b; *(volatile int*)0 = 1; }
    );

    try testing.expectError(error.AlreadyReported, runRunner(ctx, Project.forTests(tmp.dir, .c)));
    try testing.expect(std.mem.indexOf(u8, output.written(), "build script crashed") != null);
}

/// Runs a build script and checks that it fails with exactly `message`. The runner is started
/// here instead of with runRunner, which passes the script's stderr through to the terminal.
fn expectScriptError(script: []const u8, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try prepareRunner(ctx, script);

    const result = try std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ test_runner_path, "--out", test_description_path },
        .cwd = context.childCwd(ctx.cwd),
    });

    try testing.expect(!result.term.success());
    try testing.expectEqualStrings(message, result.stderr);
}

test "runtime: a target without a name is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_executable_options o = { .sources = WELD_LIST("src/") };
        \\    weld_add_executable(b, &o);
        \\}
    , "weld_add_executable: name is missing\n");
}

test "runtime: a name that would leave weld-out/ is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_executable_options o = { .name = "../app", .sources = WELD_LIST("src/") };
        \\    weld_add_executable(b, &o);
        \\}
    , "weld_add_executable(\"../app\"): a name may only contain letters, digits, '_', '-' and '.', and can't start with '.' or '-'\n");
}

test "runtime: two targets with the same name are reported, whatever the kind and case" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_executable_options app = { .name = "app", .sources = WELD_LIST("src/") };
        \\    weld_add_executable(b, &app);
        \\    weld_library_options lib = { .name = "App", .sources = WELD_LIST("lib/") };
        \\    weld_add_library(b, &lib);
        \\}
    , "weld_add_library(\"App\"): a target named \"app\" already exists\n");
}

test "runtime: a target without sources is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_executable_options o = { .name = "app" };
        \\    weld_add_executable(b, &o);
        \\}
    , "weld_add_executable(\"app\"): sources is missing\n");
}

test "runtime: a NULL handle in a link is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_executable_options o = { .name = "app", .sources = WELD_LIST("src/") };
        \\    weld_executable_link(weld_add_executable(b, &o), NULL);
        \\}
    , "weld_executable_link: lib is NULL\n");
}

test "runtime: a link from the wrong kind of target is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_library_options o = { .name = "shapes", .sources = WELD_LIST("lib/") };
        \\    weld_library* shapes = weld_add_library(b, &o);
        \\    weld_executable_link((weld_executable*)shapes, shapes);
        \\}
    , "weld_executable_link(\"shapes\"): \"shapes\" is not an executable\n");
}

test "runtime: linking an executable is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_executable_options a = { .name = "app", .sources = WELD_LIST("src/") };
        \\    weld_executable* app = weld_add_executable(b, &a);
        \\    weld_executable_options t = { .name = "tool", .sources = WELD_LIST("tool/") };
        \\    weld_executable* tool = weld_add_executable(b, &t);
        \\    weld_executable_link(app, (weld_library*)tool);
        \\}
    , "weld_executable_link(\"app\"): \"tool\" is not a library, only libraries can be linked\n");
}

test "runtime: a library linking itself is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_library_options o = { .name = "shapes", .sources = WELD_LIST("lib/") };
        \\    weld_library* shapes = weld_add_library(b, &o);
        \\    weld_library_link(shapes, shapes);
        \\}
    , "weld_library_link(\"shapes\"): a library can't link itself\n");
}

test "runtime: a link that would make a cycle is reported" {
    try expectScriptError(
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_library_options s = { .name = "shapes", .sources = WELD_LIST("shapes/") };
        \\    weld_library* shapes = weld_add_library(b, &s);
        \\    weld_library_options g = { .name = "geometry", .sources = WELD_LIST("geometry/") };
        \\    weld_library* geometry = weld_add_library(b, &g);
        \\    weld_library_options m = { .name = "math", .sources = WELD_LIST("math/") };
        \\    weld_library* math = weld_add_library(b, &m);
        \\    weld_library_link(shapes, geometry);
        \\    weld_library_link(geometry, math);
        \\    weld_library_link(math, shapes);
        \\}
    , "weld_library_link(\"math\"): \"shapes\" already links \"math\", directly or through other libraries, so this link would make a cycle\n");
}

test "runtime: linking the same library twice records it once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try prepareRunner(ctx,
        \\#include <weld/build.h>
        \\void build(weld_build* b) {
        \\    weld_library_options m = { .name = "math", .sources = WELD_LIST("math/") };
        \\    weld_library* math = weld_add_library(b, &m);
        \\    weld_executable_options a = { .name = "app", .sources = WELD_LIST("src/") };
        \\    weld_executable* app = weld_add_executable(b, &a);
        \\    weld_executable_link(app, math);
        \\    weld_executable_link(app, math);
        \\}
    );
    try runRunner(ctx, Project.forTests(tmp.dir, .c));

    const desc = try readDescription(ctx, Project.forTests(tmp.dir, .c));
    try testing.expectEqualDeep(@as([]const description.Link, &.{.{ .from = 1, .to = 0 }}), desc.links);
}

test "readDescription: reads back what the build runner wrote" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try prepareRunner(ctx, @embedFile("templates/build_lib.c"));
    try runRunner(ctx, Project.forTests(tmp.dir, .c));

    const desc = try readDescription(ctx, Project.forTests(tmp.dir, .c));

    // The template is used as it is; `weld init` replaces WELD_NAME with the project's name.
    try testing.expectEqualDeep(@as([]const TextTarget, &.{
        .{ .kind = .library, .name = "WELD_NAME", .sources = &.{"src/"}, .public_includes = &.{"include/"} },
    }), try description.toText(ctx.arena, desc));
}

test "readDescription: a different version is reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "weld-out");
    // A valid header with version 0 and four empty slices.
    const header = [_]u32{ Description.magic, 0, 0, 0, 0, 0 };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_description_path, .data = std.mem.asBytes(&header) });

    try testing.expectError(error.AlreadyReported, readDescription(ctx, Project.forTests(tmp.dir, .c)));
    // The path comes from std.fs.path.join, so it has "\" on Windows.
    const path = try std.fs.path.join(ctx.arena, &.{ "weld-out", description_name });
    const expected = try std.fmt.allocPrint(ctx.arena, "{s} isn't a description this weld can read (WrongVersion)\n", .{path});
    try testing.expectEqualStrings(expected, output.written());
}

test "readDescription: an old JSON description is reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "weld-out");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_description_path, .data = "{\"version\":1,\"targets\":[],\"links\":[]}" });

    try testing.expectError(error.AlreadyReported, readDescription(ctx, Project.forTests(tmp.dir, .c)));
    const path = try std.fs.path.join(ctx.arena, &.{ "weld-out", description_name });
    const expected = try std.fmt.allocPrint(ctx.arena, "{s} isn't a description this weld can read (WrongFormat)\n", .{path});
    try testing.expectEqualStrings(expected, output.written());
}

test "readDescription: a file with the right sizes but a bad value is reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "weld-out");
    // One target, linking target 5, which doesn't exist.
    const desc: Description = try description.fromText(ctx.arena, &.{.{ .sources = &.{"src/"} }}, &.{.{ .from = 0, .to = 5 }});
    var bytes: std.Io.Writer.Allocating = .init(ctx.arena);
    try serialize.write(Description, &bytes.writer, desc);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_description_path, .data = bytes.written() });

    try testing.expectError(error.AlreadyReported, readDescription(ctx, Project.forTests(tmp.dir, .c)));
    const path = try std.fs.path.join(ctx.arena, &.{ "weld-out", description_name });
    const expected = try std.fmt.allocPrint(ctx.arena, "{s} isn't a description this weld can read (InvalidDescription)\n", .{path});
    try testing.expectEqualStrings(expected, output.written());
}

test "describe: runs the build script and returns its targets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = @embedFile("templates/build_exe.c") });

    const desc = try describe(ctx, Home.for_tests, Zig.real_for_tests, Project.forTests(tmp.dir, .c));

    // The template is used as it is; `weld init` replaces WELD_NAME with the project's name.
    try testing.expectEqualDeep(@as([]const TextTarget, &.{
        .{ .kind = .executable, .name = "WELD_NAME", .sources = &.{"src/"}, .c_standard = .gnu17, .cpp_standard = .@"c++23" },
    }), try description.toText(ctx.arena, desc));
}

test "describe: a build writes the manifest, and a failed one leaves none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    const project = Project.forTests(tmp.dir, .c);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = @embedFile("templates/build_exe.c") });
    _ = try describe(ctx, Home.for_tests, Zig.real_for_tests, project);
    try testing.expect(try context.fileExists(ctx, test_manifest_path));
    try testing.expect(try context.fileExists(ctx, test_description_path));

    const early_exit =
        \\#include <weld/build.h>
        \\#include <stdlib.h>
        \\void build(weld_build *b) { (void)b; exit(0); }
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = early_exit });
    try testing.expectError(error.AlreadyReported, describe(ctx, Home.for_tests, Zig.real_for_tests, project));
    try testing.expect(std.mem.indexOf(u8, output.written(), "finished without writing a description") != null);
    try testing.expect(!try context.fileExists(ctx, test_manifest_path));
    try testing.expect(!try context.fileExists(ctx, test_description_path));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = @embedFile("templates/build_exe.c") });
    try expectDescribe(ctx, Home.for_tests, .built, "WELD_NAME");
    try testing.expect(try context.fileExists(ctx, test_manifest_path));

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = "this isn't C" });
    try testing.expectError(error.AlreadyReported, describe(ctx, Home.for_tests, Zig.real_for_tests, project));
    try testing.expect(!try context.fileExists(ctx, test_manifest_path));
}

test "describe: runs a C++ build script and returns its targets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    // The executable leaves the standards out, so it gets the runtime's defaults.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "build.cpp",
        .data =
        \\#include <weld/build.hpp>
        \\void build(weld::Build& b) {
        \\    b.add_executable({.name = "app", .sources = {"src/"}});
        \\    b.add_library({
        \\        .name = "shapes",
        \\        .sources = {"lib/", "extra/circle.cpp"},
        \\        .includes = {"include/"},
        \\        .c_standard = weld::CStandard::c11,
        \\        .cpp_standard = weld::CppStandard::cpp20,
        \\    });
        \\}
        ,
    });

    const desc = try describe(ctx, Home.for_tests, Zig.real_for_tests, Project.forTests(tmp.dir, .@"c++"));

    try testing.expectEqualDeep(@as([]const TextTarget, &.{
        .{ .kind = .executable, .name = "app", .sources = &.{"src/"}, .c_standard = .gnu17, .cpp_standard = .@"c++23" },
        .{
            .kind = .library,
            .name = "shapes",
            .sources = &.{ "lib/", "extra/circle.cpp" },
            .includes = &.{"include/"},
            .c_standard = .c11,
            .cpp_standard = .@"c++20",
        },
    }), try description.toText(ctx.arena, desc));
}

/// What src/fixtures/every_field.c and every_field.cpp declare. Both scripts must give exactly this.
const every_field_targets = [_]TextTarget{
    .{
        .kind = .executable,
        .name = "tool",
        .sources = &.{ "tool/", "extra/tool_main.c" },
        .includes = &.{ "tool/include/", "shared/" },
        .public_includes = &.{},
        .c_standard = .c11,
        .cpp_standard = .@"c++17",
    },
    .{
        .kind = .library,
        .name = "shapes",
        .sources = &.{ "lib/", "extra/circle.c", "extra/square.c" },
        .includes = &.{ "include/", "third_party/" },
        .public_includes = &.{ "api/", "shapes/include/" },
        .c_standard = .gnu23,
        .cpp_standard = .@"c++20",
    },
    .{
        .kind = .library,
        .name = "math",
        .sources = &.{ "math/", "extra/vec.c" },
        .includes = &.{"math/internal/"},
        .public_includes = &.{"math/include/"},
        .c_standard = .c17,
        .cpp_standard = .@"c++14",
    },
};

/// The links every_field.c and every_field.cpp make, in the order they make them: shapes links
/// math, then tool links shapes.
const every_field_links = [_]description.Link{
    .{ .from = 1, .to = 2 },
    .{ .from = 0, .to = 1 },
};

/// Runs `script` as the build script of a `language` project and checks that it declares
/// every_field_targets and every_field_links.
fn expectEveryField(language: Language, script: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = script_names.get(language), .data = script });

    const desc = try describe(ctx, Home.for_tests, Zig.real_for_tests, Project.forTests(tmp.dir, language));

    try testing.expectEqualDeep(@as([]const TextTarget, &every_field_targets), try description.toText(ctx.arena, desc));
    try testing.expectEqualDeep(@as([]const description.Link, &every_field_links), desc.links);
}

test "describe: every field of every weld_* call reaches the description, from C" {
    try expectEveryField(.c, @embedFile("fixtures/every_field.c"));
}

test "describe: every field reaches the description through the C++ wrapper too" {
    try expectEveryField(.@"c++", @embedFile("fixtures/every_field.cpp"));
}

test "describe: from a subfolder, everything happens in the project's root" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = ".{ .zig = \"" ++ Zig.default_release.version ++ "\" }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = @embedFile("templates/build_exe.c") });
    // weld runs in src/, so ctx.cwd and the project's root differ.
    var src = try tmp.dir.createDirPathOpen(testing.io, "src", .{});
    defer src.close(testing.io);
    var ctx = testContext(src, &output.writer);
    ctx.arena = arena.allocator();
    // An absolute home, like a real one: Home.for_tests is relative to ctx.cwd.
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", ctx.arena);
    const home: Home = .{
        .dir = try std.fs.path.join(ctx.arena, &.{ tmp_path, Home.for_tests.dir }),
        .runtime_dir = try std.fs.path.join(ctx.arena, &.{ tmp_path, Home.for_tests.runtime_dir }),
    };
    const project = try Project.find(ctx);
    defer project.close(testing.io);

    const desc = try describe(ctx, home, Zig.real_for_tests, project);

    try testing.expectEqual(1, desc.targets.len);
    try tmp.dir.access(testing.io, test_description_path, .{});
    try testing.expect(!try context.fileExists(ctx, "weld-out"));
}

/// A build script that takes its target's name from a header, so the tests below can change both.
const named_script =
    \\#include <weld/build.h>
    \\#include "#my name#a$$.h"
    \\void build(weld_build *b) {
    \\    weld_executable_options options = { .name = NAME, .sources = WELD_LIST("src/") };
    \\    weld_add_executable(b, &options);
    \\}
    \\
;

/// Runs describe on named_script, and checks whether it built again or used the saved
/// description, and that the target is called `name`.
fn expectDescribe(ctx: Context, home: Home, expected: enum { built, saved }, name: []const u8) !void {
    // Deleted first, so the runner is only there afterwards if describe compiled it again.
    ctx.cwd.deleteFile(ctx.io, test_runner_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const desc = try describe(ctx, home, Zig.real_for_tests, Project.forTests(ctx.cwd, .c));

    try testing.expectEqual(expected == .built, try context.fileExists(ctx, test_runner_path));
    try testing.expectEqualStrings(name, desc.targets[0].name.slice(desc.string_bytes));
}

test "describe: only builds again when a file's content or the command changed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = named_script });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "#my name#a$$.h", .data = "#define NAME \"one\"\n" });

    try expectDescribe(ctx, Home.for_tests, .built, "one");
    try expectDescribe(ctx, Home.for_tests, .saved, "one");

    // Another mtime, but the same content.
    const mtime: std.Io.Timestamp = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s };
    try tmp.dir.setTimestamps(testing.io, "#my name#a$$.h", .{ .modify_timestamp = .{ .new = mtime } });
    try expectDescribe(ctx, Home.for_tests, .saved, "one");

    // A header with the same size, then the script itself.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "#my name#a$$.h", .data = "#define NAME \"two\"\n" });
    try expectDescribe(ctx, Home.for_tests, .built, "two");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = named_script ++ "#warning WELD_WARNING_PROBE\n" });
    try expectDescribe(ctx, Home.for_tests, .built, "two");
    try testing.expectEqual(1, std.mem.count(u8, output.written(), "warning: WELD_WARNING_PROBE"));
    try testing.expect(std.mem.indexOf(u8, output.written(), "failed to compile") == null);

    output.clearRetainingCapacity();
    try expectDescribe(ctx, Home.for_tests, .saved, "two");
    try testing.expectEqualStrings("", output.written());

    // Another runtime folder, as after updating weld, changes the paths in the command.
    const other_home: Home = .{ .dir = "other-home", .runtime_dir = "other-home/runtime" };
    try expectDescribe(ctx, other_home, .built, "two");
    try expectDescribe(ctx, other_home, .saved, "two");
}

test "describe: builds again when a saved file is missing or damaged" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = named_script });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "#my name#a$$.h", .data = "#define NAME \"one\"\n" });
    try expectDescribe(ctx, Home.for_tests, .built, "one");

    for ([_][]const u8{ test_description_path, test_manifest_path }) |path| {
        try tmp.dir.deleteFile(testing.io, path);
        try expectDescribe(ctx, Home.for_tests, .built, "one");

        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "damaged" });
        try expectDescribe(ctx, Home.for_tests, .built, "one");
        try expectDescribe(ctx, Home.for_tests, .saved, "one");
    }
    // A damaged file isn't the user's problem, so nothing is printed.
    try testing.expectEqualStrings("", output.written());
}
