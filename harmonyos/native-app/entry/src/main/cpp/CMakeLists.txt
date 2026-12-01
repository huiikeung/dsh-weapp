cmake_minimum_required(VERSION 3.5.0)
project(tailscale_ohos)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
set(LIB_DIR ${NATIVERENDER_ROOT_PATH}/../../../libs/${OHOS_ARCH})

include_directories(${NATIVERENDER_ROOT_PATH})

set(GO_ENGINE_SO ${LIB_DIR}/libtailscale_go.so)
if(EXISTS ${GO_ENGINE_SO})
    # 正式路径：链接 Go c-shared 引擎（第三方预编译产物，不入库）。
    include_directories(${LIB_DIR})
    add_library(tailscale_go SHARED IMPORTED)
    set_target_properties(tailscale_go PROPERTIES
        IMPORTED_LOCATION ${GO_ENGINE_SO})
else()
    # 回退路径：引擎产物缺失时用桩实现，保证 HAP 可编译；Tailscale 页报引擎不可用。
    # 把 libtailscale_go.so/.h 放回 entry/libs/<abi>/ 后会自动切回上面的正式路径。
    message(WARNING "libtailscale_go.so not found; building the Tailscale stub (engine disabled)")
    include_directories(${NATIVERENDER_ROOT_PATH}/libtailscale_stub)
    add_library(tailscale_go SHARED libtailscale_stub/libtailscale_go_stub.c)
endif()

# EasyTier 内嵌节点引擎：entry/libs/<abi>/libeasytier_ohos.so 存在时链接真实实现，
# 否则用 C 桩（ArkTS 侧显示「引擎未构建」，但 HAP 仍可编译、可安装）。
set(EASYTIER_ENGINE_SO ${LIB_DIR}/libeasytier_ohos.so)
if(EXISTS ${EASYTIER_ENGINE_SO})
    include_directories(${LIB_DIR})
    # Rust cdylib 没写 SONAME：直接按绝对路径链接会把**主机绝对路径**写进 NEEDED，
    # 手机上 dlopen 找不到那个路径，整个 libtailscale_ohos.so 都加载失败
    # （表现就是「引擎未构建」，哪怕 .so 就在包里）。用 -l: 形式链接，NEEDED 才会是文件名。
    add_library(easytier_engine INTERFACE)
    target_link_libraries(easytier_engine INTERFACE
        "-L${LIB_DIR}"
        "-l:libeasytier_ohos.so")
else()
    message(WARNING "libeasytier_ohos.so not found; building the EasyTier stub (engine disabled)")
    include_directories(${NATIVERENDER_ROOT_PATH}/easytier_stub)
    add_library(easytier_engine SHARED easytier_stub/libeasytier_ohos_stub.c)
endif()

add_library(tailscale_ohos SHARED napi_init.cpp)

target_link_libraries(tailscale_ohos PUBLIC tailscale_go easytier_engine libace_napi.z.so libhilog_ndk.z.so)

# ── Harness 深海流体背景：XComponent(surface) + EGL/GLES3 实时渲染（移植 iOS HarnessBackground.metal）──
add_library(harness_bg SHARED harness_bg.cpp)

target_link_libraries(harness_bg PUBLIC libace_napi.z.so libace_ndk.z.so
    libEGL.so libGLESv3.so libhilog_ndk.z.so)
