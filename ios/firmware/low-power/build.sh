#!/bin/bash
# Use the active ESP-IDF environment. Keep fetched sources and binaries outside the sketch.
set -euo pipefail
cd "$(dirname "$0")"
: "${IDF_PATH:?Source ESP-IDF v5.5.5 export.sh first}"
: "${ARDUINO_DIRECTORIES_USER:?Set to the parent of the Arduino libraries directory}"
out="${JOYRIDE_BUILD_DIR:-$PWD/../../build/joyride-hands-pm}"
mkdir -p "$out/components"
out="$(cd "$out" && pwd -P)"
export JOYRIDE_IDF_COMPONENTS="$out/components" IDF_COMPONENT_MANAGER=0
core="${JOYRIDE_ARDUINO_CORE:-$HOME/Library/Arduino15/packages/esp32/hardware/esp32/3.3.12}"
test -f "$core/CMakeLists.txt" || { echo "Missing Arduino-ESP32 3.3.12 at $core" >&2; exit 1; }
if [ ! -e "$out/components/arduino" ]; then ln -s "$core" "$out/components/arduino"; fi
nimble="$out/components/esp-nimble-cpp"
if [ ! -e "$nimble" ]; then
    git clone --depth 1 --branch 2.5.0 https://github.com/h2zero/esp-nimble-cpp.git "$nimble"
fi
test "$(git -C "$nimble" rev-parse HEAD)" = e26b502297396401c166083ed66ebf5498c805a8
cmake -G Ninja -B "$out/build" -DSDKCONFIG="$out/sdkconfig" -DPYTHON="$(command -v python3)" .
cmake --build "$out/build" --parallel 8
echo "Application image: $out/build/joyride_hands.bin"
