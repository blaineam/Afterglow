# The portable core alone (Linux guest, Android NDK). SwiftPM (Package.swift) builds the same
# sources for Apple hosts and runs the tests.
cmake_minimum_required(VERSION 3.20)
project(ag_vio LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
add_library(ag_vio STATIC src/ag_vio.cpp src/camera.cpp src/dead_reckoning.cpp src/frontend.cpp src/relative_rotation.cpp src/rotation_filter.cpp src/vio_filter.cpp)
target_include_directories(ag_vio PUBLIC include PRIVATE src)
target_compile_options(ag_vio PRIVATE -Wall -Wextra -Wconversion -Werror -fno-exceptions -fno-rtti -ffp-contract=off)
