#!/usr/bin/env bash
# Run in a clean workspace with the two source checkouts beside tools/.
set -eu
test ! -e librime/plugins/tiger-native
cp -R tools/fivegram librime/plugins/tiger-native
cmake -G Ninja -S librime -B build-native \
  -DTIGER_CLAW_SOURCES="$PWD/native/cmake/claw_sources.cmake" \
  -DTIGCITR_ENGINE="$PWD/tigcitr/plugin/tigerclaw/src/main/cpp/engine" \
  -DBUILD_STATIC=OFF -DBUILD_TEST=OFF -DBUILD_MERGED_PLUGINS=ON \
  -DENABLE_LOGGING=OFF -DCMAKE_BUILD_TYPE=Release -DTIGER_CHECK_MERGED=ON
cmake --build build-native --target tiger-module-check claw-import --parallel 3
build-native/bin/tiger-module-check
