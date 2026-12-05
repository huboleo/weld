// The same targets as every_field.c, declared through the C++ wrapper (build.hpp), which turns
// them into the C structs on its own. The test expects exactly the same description from both.
#include <weld/build.hpp>

void build(weld::Build& b) {
    auto tool = b.add_executable({
        .name = "tool",
        .sources = {"tool/", "extra/tool_main.c"},
        .includes = {"tool/include/", "shared/"},
        .c_standard = weld::CStandard::c11,
        .cpp_standard = weld::CppStandard::cpp17,
    });

    auto shapes = b.add_library({
        .name = "shapes",
        .sources = {"lib/", "extra/circle.c", "extra/square.c"},
        .includes = {"include/", "third_party/"},
        .public_includes = {"api/", "shapes/include/"},
        .c_standard = weld::CStandard::gnu23,
        .cpp_standard = weld::CppStandard::cpp20,
    });

    auto math = b.add_library({
        .name = "math",
        .sources = {"math/", "extra/vec.c"},
        .includes = {"math/internal/"},
        .public_includes = {"math/include/"},
        .c_standard = weld::CStandard::c17,
        .cpp_standard = weld::CppStandard::cpp14,
    });

    shapes.link(math);
    tool.link(shapes);
}
