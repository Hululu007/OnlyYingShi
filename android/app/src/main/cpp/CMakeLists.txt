cmake_minimum_required(VERSION 3.22.1)
project(only_node_bridge)

# libnode.so is fetched by tool/fetch_android_node.sh (pinned digidem
# nodejs-mobile 24.24.0-0, SHA-256 verified) into jniLibs/<abi>/.
# It is deliberately not committed to the repo (~85MB per ABI unstripped).
add_library(node SHARED IMPORTED)
set_target_properties(node PROPERTIES
    IMPORTED_LOCATION ${CMAKE_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libnode.so)

add_library(only_node_bridge SHARED node_bridge.cpp)
target_compile_features(only_node_bridge PRIVATE cxx_std_17)
# libnode.so has DT_NEEDED libc++_shared.so; linking c++_shared here
# (with ANDROID_STL=c++_shared in build.gradle.kts) makes AGP package
# libc++_shared.so into the APK. Without it System.loadLibrary("node")
# throws UnsatisfiedLinkError on device (v1.0.2 real-device failure:
# "node exited (-1) before reporting a port", the -1 masking the throw).
target_link_libraries(only_node_bridge node log c++_shared)
# 16KB page-size alignment for our own shim too (libnode already is).
target_link_options(only_node_bridge PRIVATE "-Wl,-z,max-page-size=16384")
