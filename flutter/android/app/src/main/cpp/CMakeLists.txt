cmake_minimum_required(VERSION 3.18.1)
project(rdpcast_jni LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(rdpcast_jni SHARED rdp_jni.cpp)

find_library(log-lib log)
find_library(android-lib android)

set(FREERDP_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/freerdp")
set(FREERDP_LIB_PATH "${FREERDP_DIR}/libs/${ANDROID_ABI}/libfreerdp3.so")

if(USE_FREERDP_STUB OR NOT EXISTS "${FREERDP_LIB_PATH}")
    message(STATUS "Building rdpcast_jni in STUB mode (FREERDP_LIB_PATH=${FREERDP_LIB_PATH})")
    target_compile_definitions(rdpcast_jni PRIVATE USE_FREERDP_STUB=1)
    target_link_libraries(rdpcast_jni ${android-lib} ${log-lib})
else()
    message(STATUS "Building rdpcast_jni with FreeRDP from ${FREERDP_DIR} for ${ANDROID_ABI}")
    target_include_directories(rdpcast_jni PRIVATE "${FREERDP_DIR}/include")

    add_library(freerdp3 SHARED IMPORTED)
    set_target_properties(freerdp3 PROPERTIES IMPORTED_LOCATION
        "${FREERDP_DIR}/libs/${ANDROID_ABI}/libfreerdp3.so")

    add_library(freerdp-client3 SHARED IMPORTED)
    set_target_properties(freerdp-client3 PROPERTIES IMPORTED_LOCATION
        "${FREERDP_DIR}/libs/${ANDROID_ABI}/libfreerdp-client3.so")

    add_library(winpr3 SHARED IMPORTED)
    set_target_properties(winpr3 PROPERTIES IMPORTED_LOCATION
        "${FREERDP_DIR}/libs/${ANDROID_ABI}/libwinpr3.so")

    set(EXTRA_LIBS "")
    if(EXISTS "${FREERDP_DIR}/libs/${ANDROID_ABI}/libcrypto.so")
        add_library(rdp_crypto SHARED IMPORTED)
        set_target_properties(rdp_crypto PROPERTIES IMPORTED_LOCATION
            "${FREERDP_DIR}/libs/${ANDROID_ABI}/libcrypto.so")
        list(APPEND EXTRA_LIBS rdp_crypto)
    elseif(EXISTS "${FREERDP_DIR}/libs/${ANDROID_ABI}/libcrypto.a")
        add_library(rdp_crypto STATIC IMPORTED)
        set_target_properties(rdp_crypto PROPERTIES IMPORTED_LOCATION
            "${FREERDP_DIR}/libs/${ANDROID_ABI}/libcrypto.a")
        list(APPEND EXTRA_LIBS rdp_crypto)
    endif()

    target_link_libraries(rdpcast_jni
        freerdp3
        freerdp-client3
        winpr3
        ${EXTRA_LIBS}
        ${android-lib}
        ${log-lib})
endif()
