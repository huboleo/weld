// Calls every weld_* function with every field filled, for the end-to-end test of the C boundary
// in build_script.zig. Every value is different and none is a default, so a field that is dropped or
// swapped on its way to the description makes the test fail. every_field.cpp declares the same
// targets through the C++ wrapper.
#include <weld/build.h>

void build(weld_build* b) {
    weld_executable_options tool_options = {
        .name = "tool",
        .sources = WELD_LIST("tool/", "extra/tool_main.c"),
        .includes = WELD_LIST("tool/include/", "shared/"),
        .c_standard = WELD_C_11,
        .cpp_standard = WELD_CPP_17,
    };
    weld_executable* tool = weld_add_executable(b, &tool_options);

    weld_library_options shapes_options = {
        .name = "shapes",
        .sources = WELD_LIST("lib/", "extra/circle.c", "extra/square.c"),
        .includes = WELD_LIST("include/", "third_party/"),
        .public_includes = WELD_LIST("api/", "shapes/include/"),
        .c_standard = WELD_C_GNU23,
        .cpp_standard = WELD_CPP_20,
    };
    weld_library* shapes = weld_add_library(b, &shapes_options);

    weld_library_options math_options = {
        .name = "math",
        .sources = WELD_LIST("math/", "extra/vec.c"),
        .includes = WELD_LIST("math/internal/"),
        .public_includes = WELD_LIST("math/include/"),
        .c_standard = WELD_C_17,
        .cpp_standard = WELD_CPP_14,
    };
    weld_library* math = weld_add_library(b, &math_options);

    weld_library_link(shapes, math);
    weld_executable_link(tool, shapes);
}
