#pragma once

#include <weld/build.h>

#include <string>
#include <vector>

namespace weld {
enum class CStandard {
    c99 = WELD_C_99,
    c11 = WELD_C_11,
    c17 = WELD_C_17,
    c23 = WELD_C_23,
    gnu99 = WELD_C_GNU99,
    gnu11 = WELD_C_GNU11,
    gnu17 = WELD_C_GNU17,
    gnu23 = WELD_C_GNU23,
};

enum class CppStandard {
    cpp11 = WELD_CPP_11,
    cpp14 = WELD_CPP_14,
    cpp17 = WELD_CPP_17,
    cpp20 = WELD_CPP_20,
    cpp23 = WELD_CPP_23,
};

enum class Arch {
    x86_64 = WELD_ARCH_X86_64,
    x86 = WELD_ARCH_X86,
    aarch64 = WELD_ARCH_AARCH64,
    arm = WELD_ARCH_ARM,
};

enum class Os {
    windows = WELD_OS_WINDOWS,
    macos = WELD_OS_MACOS,
    linux = WELD_OS_LINUX,
};

enum class Abi {
    none = WELD_ABI_NONE,
    gnu = WELD_ABI_GNU,
    musl = WELD_ABI_MUSL,
    msvc = WELD_ABI_MSVC,
    gnueabi = WELD_ABI_GNUEABI,
    gnueabihf = WELD_ABI_GNUEABIHF,
    musleabi = WELD_ABI_MUSLEABI,
    musleabihf = WELD_ABI_MUSLEABIHF,
};

struct Target {
    Arch arch = {};
    Os os = {};
    Abi abi = {};
};

enum class Optimization {
    O0 = WELD_OPTIMIZATION_O0,
    O1 = WELD_OPTIMIZATION_O1,
    O2 = WELD_OPTIMIZATION_O2,
    O3 = WELD_OPTIMIZATION_O3,
    Og = WELD_OPTIMIZATION_Og,
    Os = WELD_OPTIMIZATION_Os,
    Oz = WELD_OPTIMIZATION_Oz,
};

// The fields are described at weld_executable_options in build.h. An empty name counts as left out.
struct ExecutableOptions {
    std::string name = {};
    std::vector<std::string> sources = {};
    std::vector<std::string> includes = {};
    CStandard c_standard = {};
    CppStandard cpp_standard = {};
    Target target = {};
    Optimization optimization = {};
    std::vector<std::string> compiler_flags = {};
    std::string output_path = {};
};

// The fields of ExecutableOptions, plus public_includes (see weld_library_options in build.h).
struct LibraryOptions {
    std::string name = {};
    std::vector<std::string> sources = {};
    std::vector<std::string> includes = {};
    std::vector<std::string> public_includes = {};
    CStandard c_standard = {};
    CppStandard cpp_standard = {};
    Target target = {};
    Optimization optimization = {};
    std::vector<std::string> compiler_flags = {};
    std::string output_path = {};
};

struct ProfileOptions {
    std::string name = {};
    Optimization optimization = {};
    std::vector<std::string> compiler_flags = {};
};

class Profile {
  public:
    explicit Profile(weld_profile* raw) : raw_(raw) {}
    weld_profile* raw() const {
        return raw_;
    }

    void set_default() const {
        weld_set_default_profile(raw_);
    }

  private:
    weld_profile* raw_;
};

class Library {
  public:
    explicit Library(weld_library* raw) : raw_(raw) {}
    weld_library* raw() const {
        return raw_;
    }

    void link(Library lib) const {
        weld_library_link(raw_, lib.raw());
    }

  private:
    weld_library* raw_;
};

class Executable {
  public:
    explicit Executable(weld_executable* raw) : raw_(raw) {}
    weld_executable* raw() const {
        return raw_;
    }

    void link(Library lib) const {
        weld_executable_link(raw_, lib.raw());
    }

  private:
    weld_executable* raw_;
};

namespace internal {
class CStrings {
  public:
    explicit CStrings(const std::vector<std::string>& list) {
        pointers_.reserve(list.size());
        for (const auto& s : list) {
            pointers_.push_back(s.c_str());
        }
    }
    weld_strings get() const {
        return {pointers_.data(), pointers_.size()};
    }

  private:
    std::vector<const char*> pointers_;
};

inline const char* c_name(const std::string& name) {
    return name.empty() ? nullptr : name.c_str();
}

inline weld_target c_target(Target target) {
    return {
        .arch = static_cast<weld_arch>(target.arch),
        .os = static_cast<weld_os>(target.os),
        .abi = static_cast<weld_abi>(target.abi),
    };
}
} // namespace internal

class Build {
  public:
    explicit Build(weld_build* raw) : raw_(raw) {}
    weld_build* raw() const {
        return raw_;
    }

    Executable add_executable(const ExecutableOptions& options) {
        internal::CStrings sources(options.sources);
        internal::CStrings includes(options.includes);
        internal::CStrings compiler_flags(options.compiler_flags);
        weld_executable_options c = {
            .name = internal::c_name(options.name),
            .sources = sources.get(),
            .includes = includes.get(),
            .c_standard = static_cast<weld_c_standard>(options.c_standard),
            .cpp_standard = static_cast<weld_cpp_standard>(options.cpp_standard),
            .target = internal::c_target(options.target),
            .optimization = static_cast<weld_optimization>(options.optimization),
            .compiler_flags = compiler_flags.get(),
            .output_path = internal::c_name(options.output_path),
        };
        return Executable(weld_add_executable(raw_, &c));
    }

    Library add_library(const LibraryOptions& options) {
        internal::CStrings sources(options.sources);
        internal::CStrings includes(options.includes);
        internal::CStrings public_includes(options.public_includes);
        internal::CStrings compiler_flags(options.compiler_flags);
        weld_library_options c = {
            .name = internal::c_name(options.name),
            .sources = sources.get(),
            .includes = includes.get(),
            .public_includes = public_includes.get(),
            .c_standard = static_cast<weld_c_standard>(options.c_standard),
            .cpp_standard = static_cast<weld_cpp_standard>(options.cpp_standard),
            .target = internal::c_target(options.target),
            .optimization = static_cast<weld_optimization>(options.optimization),
            .compiler_flags = compiler_flags.get(),
            .output_path = internal::c_name(options.output_path),
        };
        return Library(weld_add_library(raw_, &c));
    }

    Profile add_profile(const ProfileOptions& options) {
        internal::CStrings compiler_flags(options.compiler_flags);
        weld_profile_options c = {
            .name = internal::c_name(options.name),
            .optimization = static_cast<weld_optimization>(options.optimization),
            .compiler_flags = compiler_flags.get(),
        };
        return Profile(weld_add_profile(raw_, &c));
    }

    std::string target_name(Target target, const std::string& name) const {
        return weld_target_name(raw_, internal::c_target(target), internal::c_name(name));
    }

    std::string target_path(Target target, const std::string& name) const {
        return weld_target_path(raw_, internal::c_target(target), internal::c_name(name));
    }

  private:
    weld_build* raw_;
};

} // namespace weld

// The user's build function, defined in build.cpp.
void build(weld::Build& b);

// The C entry point the runtime calls. inline: one copy even if several .cpp files include this;
// used: emitted even though nothing in build.cpp calls it.
extern "C" {
[[gnu::used]] inline void build(weld_build* raw) {
    weld::Build b(raw);
    build(b);
}
}
