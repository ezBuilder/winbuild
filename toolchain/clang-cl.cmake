# CMake toolchain file for cross-compiling Windows (MSVC ABI) binaries on macOS
# using LLVM (clang-cl, lld-link, llvm-lib, llvm-rc, llvm-mt) and an xwin-splatted
# MSVC CRT + Windows SDK sysroot.

if(NOT DEFINED WINBUILD_ARCH OR WINBUILD_ARCH STREQUAL "")
  if(DEFINED ENV{WINBUILD_ARCH} AND NOT "$ENV{WINBUILD_ARCH}" STREQUAL "")
    set(WINBUILD_ARCH "$ENV{WINBUILD_ARCH}")
  else()
    set(WINBUILD_ARCH "x64")
  endif()
endif()
set(WINBUILD_ARCH "${WINBUILD_ARCH}" CACHE STRING "Target Windows architecture (x64, x86, arm64)")

if(WINBUILD_ARCH STREQUAL "x64")
  set(_wb_processor "AMD64")
  set(_wb_triple "x86_64-pc-windows-msvc")
  set(_wb_machine "x64")
elseif(WINBUILD_ARCH STREQUAL "x86")
  set(_wb_processor "X86")
  set(_wb_triple "i686-pc-windows-msvc")
  set(_wb_machine "x86")
elseif(WINBUILD_ARCH STREQUAL "arm64")
  set(_wb_processor "ARM64")
  set(_wb_triple "aarch64-pc-windows-msvc")
  set(_wb_machine "arm64")
else()
  message(FATAL_ERROR "winbuild: unsupported WINBUILD_ARCH '${WINBUILD_ARCH}' (expected x64, x86, or arm64)")
endif()

if(NOT DEFINED WINBUILD_LLVM OR WINBUILD_LLVM STREQUAL "")
  if(DEFINED ENV{WINBUILD_LLVM} AND NOT "$ENV{WINBUILD_LLVM}" STREQUAL "")
    set(WINBUILD_LLVM "$ENV{WINBUILD_LLVM}")
  elseif(DEFINED ENV{WINBUILD_HOME} AND NOT "$ENV{WINBUILD_HOME}" STREQUAL "")
    set(WINBUILD_LLVM "$ENV{WINBUILD_HOME}/llvm")
  else()
    set(WINBUILD_LLVM "$ENV{HOME}/.winbuild/llvm")
  endif()
endif()
set(WINBUILD_LLVM "${WINBUILD_LLVM}" CACHE PATH "Path to winbuild LLVM installation")

if(NOT DEFINED WINBUILD_SYSROOT OR WINBUILD_SYSROOT STREQUAL "")
  if(DEFINED ENV{WINBUILD_SYSROOT} AND NOT "$ENV{WINBUILD_SYSROOT}" STREQUAL "")
    set(WINBUILD_SYSROOT "$ENV{WINBUILD_SYSROOT}")
  elseif(DEFINED ENV{WINBUILD_HOME} AND NOT "$ENV{WINBUILD_HOME}" STREQUAL "")
    set(WINBUILD_SYSROOT "$ENV{WINBUILD_HOME}/winsysroot")
  else()
    set(WINBUILD_SYSROOT "$ENV{HOME}/.winbuild/winsysroot")
  endif()
endif()
set(WINBUILD_SYSROOT "${WINBUILD_SYSROOT}" CACHE PATH "Path to xwin-splatted Windows sysroot")

if(NOT EXISTS "${WINBUILD_LLVM}/bin/clang-cl")
  message(FATAL_ERROR "winbuild: clang-cl not found under WINBUILD_LLVM=${WINBUILD_LLVM}")
endif()
if(NOT IS_DIRECTORY "${WINBUILD_SYSROOT}")
  message(FATAL_ERROR "winbuild: WINBUILD_SYSROOT directory not found: ${WINBUILD_SYSROOT}")
endif()

# C runtime linkage:
#   hybrid  (default) static vcruntime/STL + the UCRT that ships with Windows 10+. The output
#           needs no VC++ redistributable. Same layout as Microsoft's HybridCRT guidance.
#   dynamic /MD: needs MSVCP140.dll/VCRUNTIME140.dll next to the exe or preinstalled.
#   static  /MT including the UCRT (pre-Windows 10 targets, in-process shell/IME DLLs).
# A project that sets CMAKE_MSVC_RUNTIME_LIBRARY itself still wins for the compile flag.
if(NOT DEFINED WINBUILD_CRT OR WINBUILD_CRT STREQUAL "")
  if(DEFINED ENV{WINBUILD_CRT} AND NOT "$ENV{WINBUILD_CRT}" STREQUAL "")
    set(WINBUILD_CRT "$ENV{WINBUILD_CRT}")
  else()
    set(WINBUILD_CRT "hybrid")
  endif()
endif()
set(WINBUILD_CRT "${WINBUILD_CRT}" CACHE STRING "C runtime linkage (hybrid, dynamic, static)")
if(NOT WINBUILD_CRT MATCHES "^(hybrid|dynamic|static)$")
  message(FATAL_ERROR "winbuild: unsupported WINBUILD_CRT '${WINBUILD_CRT}' (expected hybrid, dynamic, or static)")
endif()

# try_compile() configures a nested project that re-reads this file. Without forwarding,
# its architecture falls back to x64 and arm64/x86 feature checks test the wrong target.
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES
  WINBUILD_ARCH WINBUILD_LLVM WINBUILD_SYSROOT WINBUILD_CRT)

# Target platform identity
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_VERSION 10.0)
set(CMAKE_SYSTEM_PROCESSOR "${_wb_processor}")

set(_wb_compat_dir "${CMAKE_BINARY_DIR}/_wb_compat")
file(MAKE_DIRECTORY "${_wb_compat_dir}")

# Resource compiler: lib/rc.py runs clang and llvm-rc, and handles encodings, Windows paths, and
# resource types that they do not. CMAKE_RC_COMPILER has to be one program without arguments,
# because CMake also passes it to `cmake -E vs_link_exe`; hence this launcher.
set(_wb_rc "${_wb_compat_dir}/winbuild-rc")
string(REPLACE "'" "'\\''" _wb_rc_py "${CMAKE_CURRENT_LIST_DIR}/../lib/rc.py")
string(REPLACE "'" "'\\''" _wb_rc_llvm "${WINBUILD_LLVM}/bin")
file(CONFIGURE OUTPUT "${_wb_rc}" @ONLY CONTENT
"#!/bin/sh
exec python3 -I '${_wb_rc_py}' '${_wb_rc_llvm}' ${_wb_triple} \"$@\"
")
file(CHMOD "${_wb_rc}" PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE)
# CMake has its own rule for a compiler named llvm-rc, whose separate preprocessor run cannot read
# UTF-16. Naming ours here keeps CMake from finding llvm-rc in PATH and choosing that rule.
set(CMAKE_RC_COMPILER_INIT "${_wb_rc}")
set(CMAKE_DEPFILE_FLAGS_RC "-MF <DEP_FILE>")
set(CMAKE_NINJA_DEP_TYPE_RC gcc)

# LLVM MSVC-compatible toolchain binaries
set(CMAKE_C_COMPILER "${WINBUILD_LLVM}/bin/clang-cl" CACHE FILEPATH "" FORCE)
set(CMAKE_CXX_COMPILER "${WINBUILD_LLVM}/bin/clang-cl" CACHE FILEPATH "" FORCE)
set(CMAKE_LINKER "${WINBUILD_LLVM}/bin/lld-link" CACHE FILEPATH "" FORCE)
set(CMAKE_AR "${WINBUILD_LLVM}/bin/llvm-lib" CACHE FILEPATH "" FORCE)
set(CMAKE_RC_COMPILER "${_wb_rc}" CACHE FILEPATH "" FORCE)
set(CMAKE_MT "${WINBUILD_LLVM}/bin/llvm-mt" CACHE FILEPATH "" FORCE)
# llvm-ml assembles MASM sources for the bitness in its name; there is none for ARM64.
if(WINBUILD_ARCH STREQUAL "x64")
  set(CMAKE_ASM_MASM_COMPILER "${WINBUILD_LLVM}/bin/llvm-ml64" CACHE FILEPATH "" FORCE)
elseif(WINBUILD_ARCH STREQUAL "x86")
  set(CMAKE_ASM_MASM_COMPILER "${WINBUILD_LLVM}/bin/llvm-ml" CACHE FILEPATH "" FORCE)
endif()

set(CMAKE_C_COMPILER_TARGET "${_wb_triple}")
set(CMAKE_CXX_COMPILER_TARGET "${_wb_triple}")

# Locate MSVC CRT and Windows SDK include directories inside xwin sysroot for the resource compiler.
file(GLOB _wb_msvc_dirs LIST_DIRECTORIES true "${WINBUILD_SYSROOT}/VC/Tools/MSVC/*")
list(SORT _wb_msvc_dirs)
list(LENGTH _wb_msvc_dirs _wb_msvc_count)
if(_wb_msvc_count EQUAL 0)
  message(FATAL_ERROR "winbuild: no MSVC version found under ${WINBUILD_SYSROOT}/VC/Tools/MSVC")
endif()
list(GET _wb_msvc_dirs -1 _wb_msvc_dir)

# Report the cl.exe version that matches the CRT (14.44.x -> 19.44), not clang's default.
get_filename_component(_wb_msvc_ver "${_wb_msvc_dir}" NAME)
if(NOT _wb_msvc_ver MATCHES "^14\\.([0-9]+)")
  message(FATAL_ERROR "winbuild: cannot derive the cl.exe version from MSVC toolset '${_wb_msvc_ver}'")
endif()
set(_wb_msc_compat "19.${CMAKE_MATCH_1}")

file(GLOB _wb_sdk_inc_dirs LIST_DIRECTORIES true "${WINBUILD_SYSROOT}/Windows Kits/10/Include/*")
list(SORT _wb_sdk_inc_dirs)
list(LENGTH _wb_sdk_inc_dirs _wb_sdk_count)
if(_wb_sdk_count EQUAL 0)
  message(FATAL_ERROR "winbuild: no Windows SDK Include version found under ${WINBUILD_SYSROOT}/Windows Kits/10/Include")
endif()
list(GET _wb_sdk_inc_dirs -1 _wb_sdk_inc_dir)

# Create a minimal MSVC-compatibility header overlay for clang-cl (only written when
# missing or changed so Ninja incremental builds stay clean).
# Specifically, MSVC's /permissive mode allows double user-defined conversion in
# `std::string s = CW2A(wstr);` (ATL::CW2A -> LPSTR -> std::string), which clang-cl rejects.
set(_wb_atlconv_shim "${_wb_compat_dir}/atlconv.h")
set(_wb_atlconv_content
"#pragma once
#include_next <atlconv.h>
#if defined(__clang__) && defined(_MSC_VER) && defined(__cplusplus)
#ifndef CW2A
#define CW2A(...) (static_cast<LPSTR>(::ATL::CW2A(__VA_ARGS__)))
#endif
#ifndef CA2W
#define CA2W(...) (static_cast<LPWSTR>(::ATL::CA2W(__VA_ARGS__)))
#endif
#endif
")
set(_wb_write_shim TRUE)
if(EXISTS "${_wb_atlconv_shim}")
  file(READ "${_wb_atlconv_shim}" _wb_existing_shim)
  if(_wb_existing_shim STREQUAL _wb_atlconv_content)
    set(_wb_write_shim FALSE)
  endif()
endif()
if(_wb_write_shim)
  file(WRITE "${_wb_atlconv_shim}" "${_wb_atlconv_content}")
endif()

# Compiler flags: xwin sysroot + MSVC compatibility flags for clang-cl.
# Many MSVC-targeted C++ projects (including Flutter Windows plugins) pass /W4 /WX
# calibrated for cl.exe; disable clang-specific diagnostics that cl.exe does not emit.
set(_wb_cl_flags
  "/imsvc \"${_wb_compat_dir}\" /winsysroot \"${WINBUILD_SYSROOT}\" -fms-compatibility-version=${_wb_msc_compat} /permissive -Wno-nonportable-include-path -Wno-ignored-pragma-intrinsic -Wno-unknown-pragmas -Wno-microsoft-include -Wno-microsoft-extra-qualification -Wno-missing-field-initializers -Wno-pragma-once-outside-header -Wno-tautological-pointer-compare -Wno-c++11-narrowing"
)
set(CMAKE_C_FLAGS_INIT "${_wb_cl_flags}")
set(CMAKE_CXX_FLAGS_INIT "${_wb_cl_flags}")

# Linker flags: lld-link /winsysroot:<dir>.
set(_wb_link_flags "/winsysroot:\"${WINBUILD_SYSROOT}\"")
if(WINBUILD_CRT STREQUAL "hybrid")
  string(APPEND _wb_link_flags " /DEFAULTLIB:ucrt.lib /NODEFAULTLIB:libucrt.lib")
endif()
set(CMAKE_EXE_LINKER_FLAGS_INIT "${_wb_link_flags}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "${_wb_link_flags}")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "${_wb_link_flags}")

# Effective only under CMP0091=NEW; lib/cmake.sh passes that as the policy default so
# projects with an older cmake_minimum_required (Flutter's is 3.14) honour it too.
if(WINBUILD_CRT STREQUAL "dynamic")
  set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreadedDLL")
  set(_wb_crt_flag "/MD")
else()
  set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")
  set(_wb_crt_flag "/MT")
endif()

# xwin sysroot omits the Debug CRT by default; use the Release CRT for Debug configurations
# and run try_compile in Release when it is absent.
if(NOT EXISTS "${_wb_msvc_dir}/lib/${WINBUILD_ARCH}/msvcrtd.lib")
  set(CMAKE_TRY_COMPILE_CONFIGURATION Release)
  set(CMAKE_C_FLAGS_DEBUG_INIT "${_wb_crt_flag} /Zi /Ob0 /Od")
  set(CMAKE_CXX_FLAGS_DEBUG_INIT "${_wb_crt_flag} /Zi /Ob0 /Od")
endif()

# Resource compiler flags: there is no /winsysroot for resources, so pass include dirs explicitly.
set(CMAKE_RC_FLAGS_INIT
  "/I \"${_wb_msvc_dir}/include\" /I \"${_wb_sdk_inc_dir}/ucrt\" /I \"${_wb_sdk_inc_dir}/um\" /I \"${_wb_sdk_inc_dir}/shared\""
)

# Prevent CMake from picking up macOS host libraries/headers/packages.
set(CMAKE_FIND_ROOT_PATH "${WINBUILD_SYSROOT}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

# Allow legacy CMakeLists.txt (e.g. older Flutter plugins) under CMake 4.x.
if(NOT DEFINED CMAKE_POLICY_VERSION_MINIMUM)
  set(CMAKE_POLICY_VERSION_MINIMUM 3.5)
endif()

# MSVC CMake templates (including Flutter's windows/CMakeLists.txt) pass /wd"4100" and /WX.
# On Windows cmd.exe strips quotes from /wd"4100", whereas POSIX Ninja escapes them and
# clang-cl rejects literal quotes. Similarly, MSVC /WX targets cl.exe's warning set and
# breaks third-party plugins on clang-only warnings; map /WX -> /WX- unless WINBUILD_STRICT_WX=ON.
function(_wb_sanitize_opt opt out_var)
  string(REGEX REPLACE "^(/[wW][0-9a-zA-Z]*)\"([0-9]+)\"$" "\\1\\2" _fixed "${opt}")
  if(NOT WINBUILD_STRICT_WX AND _fixed MATCHES "^/[wW][xX]$")
    set(_fixed "/WX-")
  endif()
  set(${out_var} "${_fixed}" PARENT_SCOPE)
endfunction()

function(_wb_sanitize_dir_flags dir)
  get_directory_property(_dir_opts DIRECTORY "${dir}" COMPILE_OPTIONS)
  if(_dir_opts)
    set(_new_dir_opts)
    set(_changed FALSE)
    foreach(_opt IN LISTS _dir_opts)
      _wb_sanitize_opt("${_opt}" _fixed)
      if(NOT _fixed STREQUAL _opt)
        set(_changed TRUE)
      endif()
      list(APPEND _new_dir_opts "${_fixed}")
    endforeach()
    if(_changed)
      set_property(DIRECTORY "${dir}" PROPERTY COMPILE_OPTIONS "${_new_dir_opts}")
    endif()
  endif()

  get_directory_property(_targets DIRECTORY "${dir}" BUILDSYSTEM_TARGETS)
  foreach(_t IN LISTS _targets)
    get_target_property(_type "${_t}" TYPE)
    if(_type STREQUAL "INTERFACE_LIBRARY")
      continue()
    endif()
    get_target_property(_opts "${_t}" COMPILE_OPTIONS)
    if(_opts)
      set(_new_opts)
      set(_changed FALSE)
      foreach(_opt IN LISTS _opts)
        _wb_sanitize_opt("${_opt}" _fixed)
        if(NOT _fixed STREQUAL _opt)
          set(_changed TRUE)
        endif()
        list(APPEND _new_opts "${_fixed}")
      endforeach()
      if(_changed)
        set_target_properties("${_t}" PROPERTIES COMPILE_OPTIONS "${_new_opts}")
      endif()
    endif()
  endforeach()

  get_directory_property(_subdirs DIRECTORY "${dir}" SUBDIRECTORIES)
  foreach(_sub IN LISTS _subdirs)
    _wb_sanitize_dir_flags("${_sub}")
  endforeach()
endfunction()

if(NOT DEFINED _WB_SANITIZE_DEFERRED)
  set(_WB_SANITIZE_DEFERRED TRUE)
  cmake_language(DEFER DIRECTORY "${CMAKE_SOURCE_DIR}" CALL _wb_sanitize_dir_flags "${CMAKE_SOURCE_DIR}")
endif()
