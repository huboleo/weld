# weld

A build system for C and C++, written in Zig. A project describes its
build in `build.c` or `build.cpp`, and weld runs it.

- Read DESIGN.md before making code changes

## Commands

weld needs Zig 0.17.1.

```sh
zig build                           # build weld into zig-out/bin/
zig build run -- tooling check zig  # run weld with arguments (not `init`: it would write files here)
zig build test --summary all        # run all tests
zig fmt --check .                   # check the formatting
zig build test -Dtarget=x86_64-linux    # check that it compiles for Linux
zig build test -Dtarget=x86_64-windows  # check that it compiles for Windows
```

The last two can't run the tests on another system, so ignore "unable to execute". Only compile
errors matter.

`zig build test` prints "failed command" even when all tests pass, because some of them check error
messages. Look at the "Build Summary" line instead.

## Where things are

- `src/`: weld itself
- `src/templates/`: the files `weld init` writes into a new project
- `src/fixtures/`: build scripts and archives used by the tests
- `runtime/`: linked into every build script, implements the C API
- `shared/`: used by both `src/` and `runtime/`
- `include/weld/`: the C and C++ API for build scripts
- `tools/`: small programs that weld's own `build.zig` runs

## Code

- Zig changes a lot between versions, so don't write std code from memory. Check it in the installed
  version, `zig env` shows where it is.
- weld has to work on macOS, Linux and Windows. Join paths with `std.fs.path.join`.
- Read and write a project's files through `project.dir`, not `ctx.cwd`, because weld can be started
  in a subfolder.
- Each command has its own file. `cli.zig` only picks the command.
- If a value can be known at compile time, don't allocate it at runtime.
- For data that gets big or is looped over often, use flat arrays and indices, not pointers.
- Add a helper function only when it's needed in a few places.
- Comments are short and in plain words. They say why, not what the code already shows.
- Error messages tell the user what went wrong and, if possible, how to fix it.

## Tests

- Tests are in the same file as the code they test. They work in a temporary folder and never touch
  the real weld home.
- `context.testContext` gives a `Context` for tests. weld's code doesn't free what it allocates, so
  most tests put an `ArenaAllocator` in `ctx.arena`.
- `Home.for_tests` and `Project.forTests` are a home and a project inside the temporary folder.
- `Zig.real_for_tests` is for tests that compile something. `Zig.fake_for_tests` only has paths, for
  tests that write fake files there.
- A new file in `src/` has to be added to the `test` block in `src/main.zig`, or its tests don't run.
- A new file in `shared/` needs its own tests in `build.zig`, like `description.zig`, or a `test`
  block that imports it, like `StringTable.zig` in `serialize.zig`.

## Watch out

- Don't run `zig cc` or `zig c++` in this repo. Even `--version` and `-o /dev/null` leave `.o` files
  in the current folder.
- `build.h` has to stay valid C99. `build.hpp` uses C++23.
- A new field in the C API has to be added in all of these places: `build.h`, `build.hpp`,
  `runtime/runtime.zig`, `shared/description.zig`, both `src/fixtures/every_field` files and the
  expected targets in `src/build_script.zig`.
- The list of runtime files is in both `build.zig` and `src/build_script.zig`. They have to match.
- The `version` of the binary formats stays 1 until weld's first release.
- `src/zig-releases.zon` is generated. Change the versions in `build.zig` and run
  `zig build update-zig-releases`.
