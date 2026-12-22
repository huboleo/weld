const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const description = b.createModule(.{
        .root_source_file = b.path("shared/description.zig"),
    });

    const serialize = b.createModule(.{
        .root_source_file = b.path("shared/serialize.zig"),
    });

    description.addImport("serialize", serialize);

    const exe = b.addExecutable(.{
        .name = "weld",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // The Zig running this build, for the tests that compile something: it always exists and is
    // the pinned version, unlike a zig on the PATH. Each machine gets its own paths. Untracked,
    // because they're only strings: tracking would hash all of Zig's lib folder.
    const test_zig = b.addOptions();
    test_zig.addOptionPathUntracked("zig_exe", .zig_exe);
    test_zig.addOptionPathUntracked("zig_lib_dir", .zig_lib);
    exe.root_module.addOptions("test_zig", test_zig);

    b.installArtifact(exe);

    // Always ReleaseSafe and stripped, whatever weld is built with: the runtime runs once per
    // changed script, so speed doesn't matter, but its safety checks do (it reads what the
    // user's C code passes in). Stripping the debug info makes it ~265 KB instead of ~3.2 MB,
    // and it's the same bytes in every weld build.
    const runtime = b.addLibrary(.{
        .name = "weld_runtime",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/runtime.zig"),
            // Use the same target triple as the build runner.
            .target = b.resolveTargetQuery(.{
                .cpu_arch = target.result.cpu.arch,
                .os_tag = target.result.os.tag,
                .abi = target.result.abi,
            }),
            .optimize = .ReleaseSafe,
            .strip = true,
            .link_libc = true,
        }),
    });
    runtime.root_module.addImport("description", description);
    runtime.root_module.addImport("serialize", serialize);

    exe.root_module.addImport("description", description);
    exe.root_module.addImport("serialize", serialize);

    // build.h as Zig declarations, so the runtime's tests can compare the
    // runtime's hand-written mirrors against the real C structs.
    const build_h = b.addTranslateC(.{
        .root_source_file = b.path("include/weld/build.h"),
        .target = target,
        .optimize = optimize,
    });

    b.installArtifact(runtime);

    // weld never calls the runtime itself: it writes these files to disk and compiles each
    // project's build script with them into the build runner.
    exe.root_module.addAnonymousImport("libweld_runtime.a", .{ .root_source_file = runtime.getEmittedBin() });
    exe.root_module.addAnonymousImport("weld/build.h", .{ .root_source_file = b.path("include/weld/build.h") });
    exe.root_module.addAnonymousImport("weld/build.hpp", .{ .root_source_file = b.path("include/weld/build.hpp") });

    // The runtime's hash names its folder in weld's home (<home>/runtime/<hash>/). A step, not
    // addOption: the library only exists once it's compiled, after build.zig has run. Built for
    // this machine, because it runs during the build.
    const runtime_hash = b.addRunArtifact(b.addExecutable(.{
        .name = "runtime_hash",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/runtime_hash.zig"),
            .target = b.graph.host,
        }),
    }));
    const runtime_hash_zig = runtime_hash.addOutputFileArg("runtime_hash.zig");
    // The same sub-paths as runtime_files in src/build_script.zig: the layout is part of the hash.
    const runtime_files = [_]struct { sub_path: []const u8, path: std.Build.LazyPath }{
        .{ .sub_path = "include/weld/build.h", .path = b.path("include/weld/build.h") },
        .{ .sub_path = "include/weld/build.hpp", .path = b.path("include/weld/build.hpp") },
        .{ .sub_path = "lib/libweld_runtime.a", .path = runtime.getEmittedBin() },
    };
    for (runtime_files) |file| {
        runtime_hash.addArg(file.sub_path);
        runtime_hash.addFileArg(file.path);
    }
    exe.root_module.addAnonymousImport("runtime_hash", .{ .root_source_file = runtime_hash_zig });

    // The Zig versions weld can install; the default is the one it installs when a project doesn't
    // choose. After changing them, run `zig build update-zig-releases` and commit the file.
    const default_zig_version = "0.17.1";
    const supported_zig_versions = [_][]const u8{"0.17.1"};

    // Never part of a normal build: builds stay offline, and the hashes weld trusts only change in
    // a commit, where they can be reviewed.
    const update_zig_releases = b.addRunArtifact(b.addExecutable(.{
        .name = "update_zig_releases",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/update_zig_releases.zig"),
            .target = b.graph.host,
        }),
    }));
    update_zig_releases.has_side_effects = true;
    update_zig_releases.addArg(b.root.joinString(b.allocator, "src/zig-releases.zon") catch @panic("OOM"));
    update_zig_releases.addArg(default_zig_version);
    update_zig_releases.addArgs(&supported_zig_versions);
    b.step("update-zig-releases", "Download Zig's release index and write src/zig-releases.zon").dependOn(&update_zig_releases.step);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A module of its own, so the tests use the normal mode (Debug unless -Doptimize says
    // otherwise) and keep their debug info. The shipped ReleaseSafe library is still tested:
    // weld's tests link it into build runners and run them.
    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/runtime.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    runtime_tests.root_module.addImport("description", description);
    runtime_tests.root_module.addImport("serialize", serialize);
    runtime_tests.root_module.addImport("build_h", build_h.createModule());

    const run_runtime_tests = b.addRunArtifact(runtime_tests);

    // A module of its own: `description` has no target, it takes the one of whoever imports it.
    const description_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("shared/description.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    description_tests.root_module.addImport("serialize", serialize);

    const run_description_tests = b.addRunArtifact(description_tests);

    const serialize_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("shared/serialize.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_serialize_tests = b.addRunArtifact(serialize_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_runtime_tests.step);
    test_step.dependOn(&run_description_tests.step);
    test_step.dependOn(&run_serialize_tests.step);
}
