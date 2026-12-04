cmake_minimum_required(VERSION 3.28)
project(Context_Library C)
enable_language(ASM)
set(CMAKE_C_STANDARD 11)

add_library(Context_Library STATIC context.s)

target_sources(Context_Library PUBLIC context.h)

target_include_directories(Context_Library PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
