# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(music LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "music")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE -D_CRT_SECURE_NO_WARNINGS)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd"4100" /wd"4996")
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0" "_CRT_SECURE_NO_WARNINGS")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# If Firebase C++ SDK was extracted and specifies CMake 3.22+, patch it to 3.20 for VS 2019 compatibility.
set(_FIREBASE_SDK_DIR "${CMAKE_BINARY_DIR}/extracted/firebase_cpp_sdk_windows")
set(_FIREBASE_SDK_CMAKELISTS "${_FIREBASE_SDK_DIR}/CMakeLists.txt")
if(EXISTS "${_FIREBASE_SDK_CMAKELISTS}")
  file(READ "${_FIREBASE_SDK_CMAKELISTS}" _sdk_cmake)
  string(REPLACE "cmake_minimum_required(VERSION 3.22)" "cmake_minimum_required(VERSION 3.20)" _sdk_cmake "${_sdk_cmake}")
  string(REPLACE "set(FIREBASE_SDK_LIBDIR" "if(NOT EXISTS \"\${FIREBASE_CPP_SDK_DIR}/libs/windows/\${MSVC_VS_VERSION}/\${MSVC_RUNTIME_MODE}\")\n    set(MSVC_RUNTIME_MODE MT)\n  endif()\n  set(FIREBASE_SDK_LIBDIR" _sdk_cmake "${_sdk_cmake}")
  file(WRITE "${_FIREBASE_SDK_CMAKELISTS}" "${_sdk_cmake}")
  # The Firebase SDK picks its library folder from CMAKE_BUILD_TYPE, which is
  # empty for the Visual Studio multi-config generator, so it always resolves to
  # the "Debug" folder. The app itself is built with the release CRT (/MD), so
  # the release libraries must be present under MD/x64/Debug. Copy MD->MD and
  # MT->MT: mixing them fails to link with LNK2038 (RuntimeLibrary mismatch).
  foreach(_fb_runtime MD MT)
    set(_fb_release_dir "${_FIREBASE_SDK_DIR}/libs/windows/VS2019/${_fb_runtime}/x64/Release")
    file(GLOB _REL_LIBS "${_fb_release_dir}/*.lib")
    if(_REL_LIBS)
      file(MAKE_DIRECTORY "${_FIREBASE_SDK_DIR}/libs/windows/VS2019/${_fb_runtime}/x64/Debug")
      file(COPY ${_REL_LIBS} DESTINATION "${_FIREBASE_SDK_DIR}/libs/windows/VS2019/${_fb_runtime}/x64/Debug")
    endif()
  endforeach()
endif()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
# Google Firebase C++ SDK requires VS 2022 toolset; strip firebase plugins on Windows
# when building with VS 2019 to avoid MSVC CRT ABI conflicts.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/flutter/generated_plugins.cmake")
  file(READ "${CMAKE_CURRENT_SOURCE_DIR}/flutter/generated_plugins.cmake" _gen_plugins)
  string(REGEX REPLACE "([ \t\r\n]+)(firebase_core|cloud_firestore|firebase_auth)" "" _gen_plugins "${_gen_plugins}")
  file(WRITE "${CMAKE_CURRENT_SOURCE_DIR}/flutter/generated_plugins.cmake" "${_gen_plugins}")
endif()
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/flutter/generated_plugin_registrant.cc")
  file(READ "${CMAKE_CURRENT_SOURCE_DIR}/flutter/generated_plugin_registrant.cc" _reg_content)
  string(REGEX REPLACE "[ \t]*#include <(firebase_core|cloud_firestore|firebase_auth)/[^\n]*\n" "" _reg_content "${_reg_content}")
  string(REGEX REPLACE "[ \t]*(FirebaseCore|CloudFirestore|FirebaseAuth)PluginCApiRegisterWithRegistrar\\([^\n]*\n[ \t]*[^\n]*\\);\n" "" _reg_content "${_reg_content}")
  file(WRITE "${CMAKE_CURRENT_SOURCE_DIR}/flutter/generated_plugin_registrant.cc" "${_reg_content}")
endif()
include(flutter/generated_plugins.cmake)

# Firebase plugins are declared in pubspec.yaml, but some Flutter tool versions
# render generated_plugins.cmake without them (see docs/playlist-sync-plan.md).
# When that happens the Windows app silently ships without Firebase, so cloud
# playlist sync is disabled. Register any missing Firebase plugin here; the
# IN_LIST guard keeps this a no-op once the generated file includes them again.
# The prebuilt Firebase C++ SDK was compiled against a newer MSVC STL than
# VS2019 (14.29) provides. Re-adding the Firebase plugins under that toolset
# and linking the newest installed CRT import libraries (see below) mixes CRT
# generations in one binary and crashes in VCRUNTIME140D.dll at startup,
# before Dart ever runs (flutter run: "The log reader stopped unexpectedly").
# Only build the Firebase plugins when the compiler itself is VS2022-era or
# newer, so plugins, STL headers and CRT all come from the same toolset.
# Under VS2019 they are skipped and Dart falls back to local auth.
set(PULSE_ALLOW_MANUAL_FIREBASE TRUE)
set(PULSE_MANUAL_FIREBASE_PLUGINS FALSE)
foreach(pulse_firebase_plugin firebase_core cloud_firestore firebase_auth)
  if(PULSE_ALLOW_MANUAL_FIREBASE AND NOT "${pulse_firebase_plugin}" IN_LIST FLUTTER_PLUGIN_LIST)
    add_subdirectory(
      "flutter/ephemeral/.plugin_symlinks/${pulse_firebase_plugin}/windows"
      "plugins/${pulse_firebase_plugin}")
    # The prebuilt Firebase C++ SDK needs a newer MSVC STL than VS2019
    # provides. Linking it under VS2019 previously crashed Debug builds in
    # VCRUNTIME140D before Dart ran, while the Release build (same Windows
    # CRT version as the SDK) worked. Keep Firebase in Release only when the
    # generator is VS2019; VS2022+ gets it in every configuration.
    if(MSVC_VERSION LESS 1930)
      target_link_libraries(${BINARY_NAME} PRIVATE $<$<CONFIG:Release>:${pulse_firebase_plugin}_plugin>)
    else()
      target_link_libraries(${BINARY_NAME} PRIVATE ${pulse_firebase_plugin}_plugin)
    endif()
    # These plugins are STATIC libraries, so TARGET_FILE is a .lib that is
    # already linked into the executable. Only DLL/other runtime artifacts
    # belong next to the exe.
    get_target_property(_pulse_plugin_type ${pulse_firebase_plugin}_plugin TYPE)
    if(NOT _pulse_plugin_type STREQUAL "STATIC_LIBRARY")
      list(APPEND PLUGIN_BUNDLED_LIBRARIES $<TARGET_FILE:${pulse_firebase_plugin}_plugin>)
    endif()
    list(APPEND PLUGIN_BUNDLED_LIBRARIES ${${pulse_firebase_plugin}_bundled_libraries})
    set(PULSE_MANUAL_FIREBASE_PLUGINS TRUE)
  endif()
endforeach()
if(PULSE_MANUAL_FIREBASE_PLUGINS)
  if(MSVC_VERSION LESS 1930)
    target_compile_definitions(${BINARY_NAME} PRIVATE $<$<CONFIG:Release>:PULSE_MANUAL_FIREBASE_PLUGINS=1>)
  else()
    target_compile_definitions(${BINARY_NAME} PRIVATE PULSE_MANUAL_FIREBASE_PLUGINS=1)
  endif()
endif()

# Flutter's APPLY_STANDARD_SETTINGS defines _HAS_EXCEPTIONS=0 for every Windows
# plugin. The Firebase plugins use <any> (std::any) in their generated channel
# code, and with the VS2019 14.29 STL that makes <any> reference
# std::bad_cast(char const*), a symbol no MSVC runtime exports, so the app fails
# to link with LNK2019/LNK2001 on bad_cast. Re-enable exceptions for the
# Firebase plugins only; their SDK headers do not depend on the macro.
foreach(pulse_firebase_plugin firebase_core cloud_firestore firebase_auth)
  if(TARGET ${pulse_firebase_plugin}_plugin)
    target_compile_options(${pulse_firebase_plugin}_plugin PRIVATE /U_HAS_EXCEPTIONS)
  endif()
endforeach()

# The prebuilt Firebase C++ SDK libraries (13.13.1) were compiled against a newer
# MSVC STL than the VS2019 toolset provides: they reference internal helpers such
# as __std_find_trivial_1, _Cnd_timedwait_for_unchecked, _Avx2WmemEnabled and
# _Thrd_sleep_for, which the 14.29 import libraries do not contain. Link against
# the newest MSVC toolset installed on this machine (14.52 here), whose import
# libraries do provide them; Windows already loads that CRT version at runtime.
# NOTE: this cross-version link only ever ran together with the manual
# Firebase plugins above, which are now gated to MSVC >= 1930. Under older
# toolsets both are disabled, so 14.29 objects are never linked against the
# 14.52 CRT (that mix segfaulted in VCRUNTIME140D.dll before main()).
if(PULSE_MANUAL_FIREBASE_PLUGINS AND MSVC_VERSION LESS 1930)
  file(GLOB _pulse_msvc_libdirs
    "C:/Program Files (x86)/Microsoft Visual Studio/*/*/VC/Tools/MSVC/*/lib/x64")
  set(_pulse_newest_libdir "")
  set(_pulse_newest_version "0")
  foreach(_dir IN LISTS _pulse_msvc_libdirs)
    if(EXISTS "${_dir}/msvcprt.lib")
      get_filename_component(_ver "${_dir}" PATH)
      get_filename_component(_ver "${_ver}" PATH)
      get_filename_component(_ver "${_ver}" NAME)
      if(_ver VERSION_GREATER _pulse_newest_version)
        set(_pulse_newest_version "${_ver}")
        set(_pulse_newest_libdir "${_dir}")
      endif()
    endif()
  endforeach()
  if(_pulse_newest_libdir)
    message(STATUS "Pulse: linking C++ runtime from MSVC ${_pulse_newest_version}")
    target_link_directories(${BINARY_NAME} PRIVATE "$<$<CONFIG:Release>:${_pulse_newest_libdir}>")
  endif()
endif()


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "Install path" FORCE)

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Copy the local Google OAuth client config next to the executable.
# The file is git-ignored (it holds the Desktop client secret), so it is bundled
# only when present on the build machine. Without it the release app cannot find
# the credentials, because its working directory is no longer the project root.
set(GOOGLE_OAUTH_CONFIG "${CMAKE_CURRENT_SOURCE_DIR}/../google_oauth.local.json")
if(EXISTS "${GOOGLE_OAUTH_CONFIG}")
  install(FILES "${GOOGLE_OAUTH_CONFIG}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)
