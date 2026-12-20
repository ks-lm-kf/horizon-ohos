cmake_minimum_required(VERSION 3.5.0)
project(horizon_bridge)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
include_directories(${NATIVERENDER_ROOT_PATH})

add_library(horizon_ohos SHARED IMPORTED)
set_target_properties(horizon_ohos PROPERTIES
    IMPORTED_LOCATION ${NATIVERENDER_ROOT_PATH}/../../../libs/${OHOS_ARCH}/libhorizon_ohos.so
)

add_library(horizon_bridge SHARED bridge.cpp)
target_link_libraries(horizon_bridge PUBLIC
    horizon_ohos
    libace_napi.z.so
    libace_ndk.z.so
    libhilog_ndk.z.so
    libnative_window.so
)
