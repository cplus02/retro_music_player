cmake_minimum_required(VERSION 3.15)
project(gearmulator VERSION ${GEARMULATOR_VERSION})

# Use the upstream targets, including 88emu_bundle's transitive archive list,
# without configuring unrelated plugins, GUIs or their git submodules.
set(src "${GEARMULATOR}/source")
include("${src}/cmake/base.cmake")
# SwiftPM needs native objects rather than toolchain-specific LTO bitcode.
add_compile_options(-fno-lto)
set(ASMJIT_STATIC TRUE)
set(ASMJIT_NO_INSTALL TRUE)
set(BUILD_SHARED_LIBS OFF)
set(BUILD_TESTING OFF)
set(gearmulator_SYNTH_88EMU ON)
foreach(dir cpu 3rdparty/libresample framework/baseLib framework/synthLib framework/hardwareLib ronaldo)
    add_subdirectory("${src}/${dir}" "${dir}")
endforeach()
