#!/bin/bash
# Create our own simulator so tests never use a personal photo library or saved pairing.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/checks
umask 077
scratch="$(mktemp -d "$PWD/build/checks/remote.XXXXXX")"
device=""
server=""
runner=""
cleanup() {
    if [[ -n "$runner" ]]; then kill "$runner" 2>/dev/null || true; fi
    if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; fi
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device"
    fi
    if [[ -f "$scratch/code.png" ]]; then unlink "$scratch/code.png"; fi
    rmdir "$scratch"
}
trap cleanup EXIT

name="MicPhone-E2E-$$"
binary=build/checks/CheckRemote
mode="${1:-}"
if [[ "$mode" == "--audio" || "$mode" == "--voice" || "$mode" == "--audio-mock" || "$mode" == "--voice-mock" ]]; then
    flags=(-D MICPHONE_TEST_AUDIO)
    if [[ "${mode%-mock}" == "--voice" ]]; then
        flags+=(-D MICPHONE_TEST_VOICE)
        name="MicPhone-E2E-Voice-$$"
        binary=build/checks/CheckVoice
    else
        name="MicPhone-E2E-Audio-$$"
        binary=build/checks/CheckAudio
    fi
    if [[ "$mode" == *-mock ]]; then
        binary+="Mock"
        flags+=(-D MICPHONE_TEST_MOCK)
    else
        scripts/build-driver.sh
        build/driver/MicPhoneAudioProbe inspect
        defaults="$(build/driver/MicPhoneAudioProbe defaults)"
        mkdir -p build/feed-checks
        echo 'module MicPhoneFeed { header "../../Sources/MicPhoneFeed/include/MicPhoneFeed.h" export * }' > build/feed-checks/module.modulemap
        xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror -I Sources/MicPhoneFeed/include \
            -c Sources/MicPhoneFeed/MicPhoneFeed.cpp -o build/feed-checks/Feed.o
        flags+=(-I build/feed-checks -lc++ -framework CoreAudio build/feed-checks/Feed.o)
    fi
    xcrun swiftc -parse-as-library "${flags[@]}" Sources/MicPhoneCore/*.swift Sources/MicPhoneLink/*.swift \
        scripts/check-remote.swift -o "$binary"
elif [[ -z "$mode" ]]; then
    swiftc -parse-as-library Sources/MicPhoneCore/*.swift Sources/MicPhoneLink/*.swift \
        scripts/check-remote.swift -o "$binary"
else
    echo "Usage: $0 [--audio|--voice|--audio-mock|--voice-mock]" >&2
    exit 2
fi
device="$(xcrun simctl create "$name" com.apple.CoreSimulator.SimDeviceType.iPhone-16)"
xcrun simctl bootstatus "$device" -b
options=(-project iOS/MicPhone.xcodeproj -scheme MicPhoneIOS -configuration Debug
    -derivedDataPath "$PWD/build/iOSsim" -destination "platform=iOS Simulator,id=$device"
    -parallel-testing-enabled NO)
xcodebuild "${options[@]}" build-for-testing
# The first media import after Xcode has prepared a new device can take a
# minute. Warm up Photos before the 90-second ticket starts its clock.
xcrun simctl addmedia "$device" iOS/MicPhone/Assets.xcassets/AppIcon.appiconset/AppIcon.png
plans=(build/iOSsim/Build/Products/MicPhoneIOS_iphonesimulator*.xctestrun)
plan="${plans[0]}"
for candidate in "${plans[@]}"; do
    if [[ "$candidate" -nt "$plan" ]]; then plan="$candidate"; fi
done
# Start Xcode before issuing the 90-second pairing ticket. A fresh simulator
# can spend most of that window installing the test runner and opening Photos.
result="build/checks/Remote-$device.xcresult"
xcodebuild test-without-building -xctestrun "$plan" -destination "platform=iOS Simulator,id=$device" \
    -parallel-testing-enabled NO -resultBundlePath "$result" &
runner=$!
while [[ ! -d "$result" ]]; do
    kill -0 "$runner"
    sleep 0.2
done
"$binary" --simulator-qr "$scratch/code.png" &
server=$!
for ((i=0; i<150; i++)); do
    if [[ -s "$scratch/code.png" ]]; then break; fi
    kill -0 "$server"
    sleep 0.1
done
xcrun simctl addmedia "$device" "$scratch/code.png"
wait "$runner"
runner=""
wait "$server"
server=""
if [[ "$mode" == "--audio" || "$mode" == "--voice" ]]; then
    [[ "$(build/driver/MicPhoneAudioProbe defaults)" == "$defaults" ]]
    echo "PASS 默认输入输出保持不变"
fi
echo "PASS simulator + Mac"
