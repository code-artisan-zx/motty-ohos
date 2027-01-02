cmake_minimum_required(VERSION 3.5.1)
project(vivashell)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DEFINED CMAKE_OHOS_ARCH_ABI)
    set(CMAKE_OHOS_ARCH_ABI arm64-v8a)
endif()

message(STATUS "[viva-ohos] target arch: ${CMAKE_OHOS_ARCH_ABI}")

# 不把构建目录写进 RPATH（避免 .so 泄露本机路径；也不需要，系统会从
# /data/storage/el1/bundle/libs/<abi> 解析随包原生库）。
set(CMAKE_SKIP_BUILD_RPATH TRUE)
set(CMAKE_SKIP_INSTALL_RPATH TRUE)

# ---- NAPI 桥 ---------------------------------------------------------------
add_library(vivashell SHARED viva_bridge.cpp)

target_include_directories(vivashell PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

target_link_libraries(vivashell PUBLIC
    libace_napi.z.so      # NAPI
    libhilog_ndk.z.so     # hilog（Go 侧日志也经这里落地）
    libnative_window.so   # OHNativeWindow（surfaceId → 窗口句柄）
    libace_ndk.z.so       # ArkUI NDK（自定义无障碍节点）
    dl                    # dlopen / dlsym（加载 libvivaohos.so）
)
