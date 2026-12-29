// Calls every weld_* function with every field filled, for the end-to-end test of the C boundary
// in build_script.zig. All three targets share a platform. A field that is dropped or
// swapped on its way to the description makes the test fail. every_field.cpp declares the same
// targets through the C++ wrapper.
#include <weld/build.h>

void build(weld_build* b) {
    weld_profile_options debug_options = {
        .name = "debug",
        .optimization = WELD_OPTIMIZATION_O0,
        .compiler_flags = WELD_LIST("-Wall", "-DDEBUG", "-Wall"),
    };
    weld_profile* debug = weld_add_profile(b, &debug_options);
    weld_profile_options checks = { .name = "checks" };
    weld_add_profile(b, &checks);
    weld_set_default_profile(debug);
    weld_set_default_profile(debug);

    const weld_target target = { .arch = WELD_ARCH_X86_64, .os = WELD_OS_LINUX, .abi = WELD_ABI_GNU };
    weld_executable_options tool_options = {
        .name = weld_target_name(b, target, "tool"),
        .sources = WELD_LIST("tool/", "extra/tool_main.c"),
        .includes = WELD_LIST("tool/include/", "shared/"),
        .c_standard = WELD_C_11,
        .cpp_standard = WELD_CPP_17,
        .target = target,
        .optimization = WELD_OPTIMIZATION_O0,
        .compiler_flags = WELD_LIST("-Wall", "-DNAME=two words"),
        .output_path = weld_target_path(b, target, "app"),
    };
    weld_executable* tool = weld_add_executable(b, &tool_options);

    weld_library_options shapes_options = {
        .name = "shapes",
        .sources = WELD_LIST("lib/", "extra/circle.c", "extra/square.c"),
        .includes = WELD_LIST("include/", "third_party/"),
        .public_includes = WELD_LIST("api/", "shapes/include/"),
        .c_standard = WELD_C_GNU23,
        .cpp_standard = WELD_CPP_20,
        .target = target,
        .optimization = WELD_OPTIMIZATION_Os,
        .compiler_flags = WELD_LIST("-include", "my header.h"),
        .output_path = "linux/geometry",
    };
    weld_library* shapes = weld_add_library(b, &shapes_options);

    weld_library_options math_options = {
        .name = "math",
        .sources = WELD_LIST("math/", "extra/vec.c"),
        .includes = WELD_LIST("math/internal/"),
        .public_includes = WELD_LIST("math/include/"),
        .c_standard = WELD_C_17,
        .cpp_standard = WELD_CPP_14,
        .target = target,
        .optimization = WELD_OPTIMIZATION_O3,
        .compiler_flags = WELD_LIST("-Wextra", "-Wall", "-Wextra"),
        .output_path = "linux/numbers",
    };
    weld_library* math = weld_add_library(b, &math_options);

    weld_library_link(shapes, math);
    weld_executable_link(tool, shapes);
}
