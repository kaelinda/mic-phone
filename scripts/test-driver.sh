#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-driver.sh
tests=build/driver-checks
mkdir -p "$tests"
flags=(-std=c++17 -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror)
xcrun clang++ "${flags[@]}" Tests/Driver/TimelineTests.cpp -o "$tests/TimelineTests"
xcrun clang++ "${flags[@]}" Tests/Driver/HostTests.cpp -framework CoreAudio -framework CoreFoundation -o "$tests/HostTests"
"$tests/TimelineTests"
"$tests/HostTests" "$PWD/build/driver/MicPhone.driver"
build/driver/MicPhoneAudioProbe self-test
xcrun clang++ "${flags[@]}" Tests/Feed/PlaybackBufferTests.cpp -o "$tests/PlaybackBufferTests"
"$tests/PlaybackBufferTests"
