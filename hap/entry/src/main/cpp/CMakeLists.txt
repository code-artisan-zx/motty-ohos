cmake_minimum_required(VERSION 3.5.1)
project(mottyshell)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DEFINED CMAKE_OHOS_ARCH_ABI)
    set(CMAKE_OHOS_ARCH_ABI arm64-v8a)
endif()

message(STATUS "[motty-ohos] target arch: ${CMAKE_OHOS_ARCH_ABI}")

# 不把构建目录写进 RPATH（避免 .so 里泄露本机路径；功能上也不需要，系统会从
# /data/storage/el1/bundle/libs/<abi> 解析随包原生库）。
set(CMAKE_SKIP_BUILD_RPATH TRUE)
set(CMAKE_SKIP_INSTALL_RPATH TRUE)

# ---- NAPI 桥 ---------------------------------------------------------------
add_library(mottyshell SHARED motty_bridge.cpp)

target_include_directories(mottyshell PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

target_link_libraries(mottyshell PUBLIC
    # NAPI 与 hilog 是系统库，不要往 entry/libs 里拷。
    libace_napi.z.so
    libhilog_ndk.z.so
    # NCP 原生子进程 API（OH_Ability_StartNativeChildProcess / KillChildProcess）。
    # 若 SDK 里该库名不同，按实际调整（同类项目 在 Rust 侧用 #[link(name="child_process")]）。
    child_process
)
