// The same targets as every_field.c, declared through the C++ wrapper (build.hpp), which turns
// them into the C structs on its own. The test expects exactly the same description from both.
#include <weld/build.hpp>

void build(weld::Build& b) {
    auto debug = b.add_profile({
        .name = "debug",
        .optimization = weld::Optimization::O0,
        .compiler_flags = {"-Wall", "-DDEBUG", "-Wall"},
    });
    b.add_profile({.name = "checks"});
    debug.set_default();

    const weld::Target target = { .arch = weld::Arch::x86_64, .os = weld::Os::linux, .abi = weld::Abi::gnu };
    auto tool = b.add_executable({
        .name = b.target_name(target, "tool"),
        .sources = {"tool/", "extra/tool_main.c"},
        .includes = {"tool/include/", "shared/"},
        .c_standard = weld::CStandard::c11,
        .cpp_standard = weld::CppStandard::cpp17,
        .target = target,
        .optimization = weld::Optimization::O0,
        .compiler_flags = {"-Wall", "-DNAME=two words"},
        .output_path = b.target_path(target, "app"),
    });

    auto shapes = b.add_library({
        .name = "shapes",
        .sources = {"lib/", "extra/circle.c", "extra/square.c"},
        .includes = {"include/", "third_party/"},
        .public_includes = {"api/", "shapes/include/"},
        .c_standard = weld::CStandard::gnu23,
        .cpp_standard = weld::CppStandard::cpp20,
        .target = target,
        .optimization = weld::Optimization::Os,
        .compiler_flags = {"-include", "my header.h"},
        .output_path = "linux/geometry",
    });

    auto math = b.add_library({
        .name = "math",
        .sources = {"math/", "extra/vec.c"},
        .includes = {"math/internal/"},
        .public_includes = {"math/include/"},
        .c_standard = weld::CStandard::c17,
        .cpp_standard = weld::CppStandard::cpp14,
        .target = target,
        .optimization = weld::Optimization::O3,
        .compiler_flags = {"-Wextra", "-Wall", "-Wextra"},
        .output_path = "linux/numbers",
    });

    shapes.link(math);
    tool.link(shapes);
}
