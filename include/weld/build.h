#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char* const* items;
    size_t count;
} weld_strings;

#define WELD_LIST(...)                                                                             \
    ((weld_strings){(const char* const[]){__VA_ARGS__},                                            \
                    sizeof((const char* const[]){__VA_ARGS__}) / sizeof(const char*)})

typedef enum {
    WELD_C_99 = 1, // 0 is left for "not set"
    WELD_C_11,
    WELD_C_17,
    WELD_C_23,
    WELD_C_GNU99,
    WELD_C_GNU11,
    WELD_C_GNU17,
    WELD_C_GNU23,
} weld_c_standard;

typedef enum {
    WELD_CPP_11 = 1, // 0 is left for "not set"
    WELD_CPP_14,
    WELD_CPP_17,
    WELD_CPP_20,
    WELD_CPP_23,
} weld_cpp_standard;

// Zero means the setting was omitted. The names follow Zig's target spellings.
typedef enum {
    WELD_ARCH_X86_64 = 1,
    WELD_ARCH_X86,
    WELD_ARCH_AARCH64,
    WELD_ARCH_ARM,
} weld_arch;

typedef enum {
    WELD_OS_WINDOWS = 1,
    WELD_OS_MACOS,
    WELD_OS_LINUX,
} weld_os;

typedef enum {
    WELD_ABI_NONE = 1, // Explicit "none", as in aarch64-macos-none.
    WELD_ABI_GNU,
    WELD_ABI_MUSL,
    WELD_ABI_MSVC,
    // 32-bit ARM on Linux.
    WELD_ABI_GNUEABI,
    WELD_ABI_GNUEABIHF,
    WELD_ABI_MUSLEABI,
    WELD_ABI_MUSLEABIHF,
} weld_abi;

typedef struct {
    weld_arch arch;
    weld_os os;
    weld_abi abi;
} weld_target;

typedef enum {
    WELD_OPTIMIZATION_O0 = 1,
    WELD_OPTIMIZATION_O1,
    WELD_OPTIMIZATION_O2,
    WELD_OPTIMIZATION_O3,
    WELD_OPTIMIZATION_Og,
    WELD_OPTIMIZATION_Os,
    WELD_OPTIMIZATION_Oz,
} weld_optimization;

// Use '/' as the path separator in sources, includes, public_includes and output_path,
// even on Windows.
typedef struct {
    // Required, and unique among all targets, whatever the case ("app" and "App" clash). Only
    // letters, digits, '_', '-' and '.', and no '.' or '-' at the start.
    const char* name;
    // Required. A file stands for itself, a directory for every C and C++ source under it.
    // A directory is also searched for #include "...", so "net/http.h" is found from any file
    // below it. It is never searched for #include <...>.
    // A path starting with '!' is left out: {"src/", "!src/experimental/"}. A file or directory
    // named on its own is always kept, and a missing excluded path is an error.
    weld_strings sources;
    // Optional. Searched for #include <...>, only by this target's own files.
    weld_strings includes;
    // Optional, WELD_C_GNU17 if left out.
    weld_c_standard c_standard;
    // Optional, WELD_CPP_23 if left out.
    weld_cpp_standard cpp_standard;
    // Omit for the host. Otherwise set arch and os. An omitted abi uses Zig's default.
    weld_target target;
    // Omit for the build profile's default. O0 explicitly disables optimization.
    weld_optimization optimization;
    // Optional. One nonempty argument per entry, in order, for this target's C and C++ sources.
    weld_strings compiler_flags;
    // Optional. Relative to bin/ for executables or lib/ for libraries, e.g. "linux/app".
    // Defaults to name. Weld adds the platform prefix and extension to the last component.
    const char* output_path;
} weld_executable_options;

// The fields of weld_executable_options, plus public_includes.
typedef struct {
    const char* name;
    weld_strings sources;
    weld_strings includes;
    // Optional. Like includes, but also used by every target that links this library, directly or
    // through other libraries.
    weld_strings public_includes;
    weld_c_standard c_standard;
    weld_cpp_standard cpp_standard;
    weld_target target;
    weld_optimization optimization;
    weld_strings compiler_flags;
    const char* output_path;
} weld_library_options;

typedef struct {
    const char* name;
    weld_optimization optimization;
    weld_strings compiler_flags;
} weld_profile_options;

typedef struct weld_executable weld_executable;

typedef struct weld_library weld_library;

typedef struct weld_profile weld_profile;

typedef struct weld_build weld_build;

weld_executable* weld_add_executable(weld_build* b, const weld_executable_options* options);

weld_library* weld_add_library(weld_build* b, const weld_library_options* options);

weld_profile* weld_add_profile(weld_build* b, const weld_profile_options* options);

void weld_set_default_profile(weld_profile* profile);

const char* weld_target_name(weld_build* b, weld_target target, const char* name);

const char* weld_target_path(weld_build* b, weld_target target, const char* name);

// target links lib, and gets lib's public_includes. Linking the same library twice does
// nothing. A link that would make a cycle (a library ending up linking itself) stops the
// script.
void weld_executable_link(weld_executable* target, weld_library* lib);

void weld_library_link(weld_library* target, weld_library* lib);

void build(weld_build* b);

#ifdef __cplusplus
}
#endif
