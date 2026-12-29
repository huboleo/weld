# Design

How weld works and why. Today `weld init` and a part of `weld tooling` work. `build`, `run`, `test`,
`fmt`, `lint` and `help` don't do anything yet.

## Main ideas

- **The script describes, weld executes.** `build.c` only says which targets exist. It never
  compiles anything itself.
- **weld runs the build itself.** It doesn't use Ninja or generate files for another build tool.
- **Zig is the compiler.** weld downloads an exact version and never uses one from the system. Zig
  brings libc and libc++, so nothing else has to be installed.
- **The API is C first.** Every feature is designed in `build.h`, and `build.hpp` wraps it for C++.
- **Every project has a build script**, but a simple project never has to edit it.

## How it fits together

```text
build.c + runtime
      |  compiled with zig cc
      v
weld-out/build-runner
      |  weld runs it
      v
weld-out/description
      |  weld reads it
      v
compile_commands.json now, weld build later
```

1. weld finds the project and the Zig version it uses.
2. It compiles the build script together with the runtime into a program, the build runner.
3. The build runner calls the user's `build` function and writes down every target it declared.
4. weld reads that description and does the actual work.

If the saved description is up to date, weld skips steps 2 and 3 even if the runner was deleted.
`describe` in `src/build_script.zig` does steps 2 and 3 and reads the description.

## Commands and errors

- Every command gets parsed in `cli.zig`. If the command is supported by weld, it gets dispatched to
  the file that is responsible for it, like `init.zig` in case of the `weld init` command, where it
  gets parsed further. Every command's file has a `run` function, which accepts the context and
  arguments.
- Errors are handled in the same file by printing to stderr and then returning
  `error.AlreadyReported`, which goes up the call stack. `main` turns it into exit code 1.
- Any other error is unexpected and keeps Zig's error trace.
- `Context` holds what every command needs: I/O, memory, the current folder, environment variables
  and output. Everything is allocated in one arena, which is freed when weld exits.
- A command checks its arguments before it touches weld's home or downloads anything.

## What weld init does

`src/init.zig`. `weld init c` or `weld init c++` makes a new project in the current folder. `--lib`
makes a library and `--no-git` skips git.

1. It checks the arguments and makes the project's name from the folder's name.
2. It installs Zig if it's missing. This happens before the first file is written, so a failed
   download leaves nothing behind.
3. It writes the source files, the build script, `weld.zon` and the settings for clangd, clang-format
   and clang-tidy. Except for `weld.zon`, the contents come from `src/templates/`. A file that already
   exists is never overwritten.
4. It gets the description and writes `compile_commands.json`, so clangd works right away. This can
   run an existing build script in the folder.
5. It runs `git init` and writes `.gitignore`. Inside an existing repository it only writes
   `.gitignore`.

## Main parts

### Project

`src/Project.zig`. The project's root is the folder with `weld.zon`, which stores the Zig version:

```zig
.{ .zig = "0.17.1" }
```

weld looks for it from the current folder up. It stops at the first folder with `weld.zon`, `build.c`
or `build.cpp`. A build script without `weld.zon` is an error, so weld never picks a project further
up by accident.

### Zig and weld's home

- `src/Home.zig` finds weld's home, the folder where weld keeps its own files (see "Files on disk").
- `src/Zig.zig` knows which Zig versions weld supports and where an installed one is.
- `src/tooling.zig` has the `weld tooling` command. It also has `ensureZigIsInstalled`, which checks
  the hash of the downloaded Zig. Every command that runs Zig calls it first.

For now weld always uses its default Zig. The version in `weld.zon` is read and checked, but it will
only be used by `weld build`.

### Build script API

`include/weld/build.h` for C and `include/weld/build.hpp` for C++. A script adds a target by filling a
struct with options:

```c
weld_executable_options options = {
    .name = "app",
    .sources = WELD_LIST("src/", "!src/old/"),
};
weld_executable *app = weld_add_executable(b, &options);
```

- `name` and `sources` are required. A field that is left out is 0, which means "not set", so weld
  uses its default.
- A source is a file or a folder. A path starting with `!` is left out.
- `includes` are only for the target itself. A library also has `public_includes`, which every target
  that links it gets too, directly or through other libraries.
- `build.hpp` only wraps the C functions. It also defines the C `build` function, which calls the
  user's C++ one.

### Runtime

`runtime/runtime.zig`. It implements the functions from `build.h` and has the `main` of the build
runner. It's compiled when weld is built and embedded in the weld binary, so it never has to compile
with the project's Zig version.

A mistake in the script, like a missing name, ends it with an error message. The separate process
isolates crashes. It doesn't sandbox the script, which runs native code with your permissions.

### Description

`shared/description.zig`. What the build script declared: the targets, and which target links which.

Sources are stored as written, for example `"src/"`. weld looks up the files itself
(`src/paths.zig`), so adding a file doesn't mean running the script again. When scanning the project
root, weld skips the build script, `weld-out` and `.git`. Nested paths like `src/build.c` and files
named explicitly in `sources` are still included.

### Manifest and build script cache

`src/Manifest.zig`. weld caches the description the build script produced. The manifest tracks the
compiler command and the files listed in the compiler's depfile, `weld-out/build-runner.d`. The
command hash covers the paths to Zig and the runtime, so it changes with the Zig version or the
runtime hash.

- A missing file or a different size means the file changed. For a file of the same size, weld checks
  the later of its modification time (`mtime`) and status change time (`ctime`). Replacing a file can
  preserve its `mtime`.
- If the saved timestamp matches, weld skips reading the file. Otherwise it compares content hashes
  so a change to metadata alone doesn't cause a rebuild.
- Some file systems round timestamps to 2 seconds. For a timestamp less than 2 seconds old, weld
  stores zero so it checks the content again next time.
- Before rebuilding, weld deletes the old manifest first, then the description. It writes the new
  manifest only after reading a valid description. If any input's timestamp is at or after the start
  of the build, weld skips writing the manifest. Coarse timestamps can still hide quick edits.

The same tracked inputs should always give the same description. weld doesn't track environment
variables read with `getenv` or files the script opens itself. A new optional header can also go
unnoticed if it wasn't in the last depfile. Delete `weld-out/manifest` to force weld to regenerate
the description the next time it needs one.

### Binary format

`shared/serialize.zig`. The description and the manifest are stored the same way: a short header, then
plain arrays. There are no pointers. Text is stored once, and everything refers to it by its
position. Values are checked after reading, so the rest of weld can trust them.

### compile_commands.json

`src/compile_commands.zig`. This file tells clangd how each source file is compiled. weld never runs
the commands in it. For now only `weld init` writes it, and later every `weld build` will.

The commands start with `clang` or `clang++` and not with `zig cc`, because clangd reads the compiler's
name from the first word only.

1. weld finds the source files of every target. If one is missing, it stops here, before anything is
   written.
2. The first entry is the build script, so clangd works in `build.c` too.
3. Each source entry uses its target's language standard, explicit optimization level (if any),
   compiler flags and include folders. It also gets the public includes of linked libraries and
   Zig's own flags. Source folders are passed as `-iquote`, so `#include "net/http.h"` works from
   any file in the target.
4. The JSON is made in chunks of about 64 KB, and each one is compared with the old file. At the first
   difference weld starts a temporary file, which replaces the old one at the end. If there is no
   difference, nothing is written, so clangd doesn't reload the file for nothing.

Step 4 is in `src/FileUpdate.zig`, which can be used for other files too.

For now, clangd uses the host triple for both the build script and project sources, even when a
target specifies another platform. `src/zig_flags.zig` gets Clang's target spelling, libc and libc++
header paths and defines from dry runs of `zig cc` and `zig c++`. weld checks the host triple, Zig's
version and library path before reusing the cached flags.

## Files on disk

In the project, not in git:

```text
weld-out/
  build-runner            the compiled build script
  build-runner.d          the headers it includes
  description             what the script declared
  manifest                what was built, and from which files
  lock                    so two welds take turns
  compile_commands.json   for clangd
```

In weld's home, shared by all projects:

```text
zig/<version>/      installed Zig versions
runtime/<hash>/     build.h, build.hpp and the runtime library
zig-flags.json      Zig's flags for clangd
```

| System  | weld's home                                                  |
|---------|--------------------------------------------------------------|
| macOS   | `~/Library/Application Support/weld`                         |
| Linux   | `$XDG_DATA_HOME/weld`, or `~/.local/share/weld` if it's unset |
| Windows | `%LOCALAPPDATA%\weld`                                        |

`WELD_HOME` changes it to another folder.

Zig and the runtime are first written to a `.tmp` folder and renamed at the end, so a half-finished
install is never used. A lock makes sure only one weld installs at a time.

## Decisions

- There is no lockfile, because `weld.zon` stores one exact Zig version.
- The download links and hashes of the supported Zig versions are built into weld, so they can only
  change in a commit. A new Zig version needs a new weld.
- The build runner writes the description to a file and not to stdout, because the script can use
  `printf`. weld also reads that file on the next run if nothing changed.
- The description and the manifest are stored in a binary format, because it's much faster to read
  than JSON or ZON.
- weld has its own manifest and doesn't use `std.Build.Cache`, because that one is made for keeping
  many versions of the same output, and its API isn't stable.
- There is one manifest for the whole project, so a header used by many files is stored and checked
  only once.
