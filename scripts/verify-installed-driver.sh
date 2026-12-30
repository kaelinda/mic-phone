#!/bin/bash
# Only the probe handles audio. Each invocation is a separate HAL client.
set -euo pipefail
cd "$(dirname "$0")/.."
probe=build/driver/MicPhoneAudioProbe
if [[ ! -x "$probe" ]]; then scripts/build-driver.sh; fi

"$probe" inspect
mkdir -p build/driver-checks
capture=build/driver-checks/CaptureTests
xcrun swiftc -O -warnings-as-errors -target "$(uname -m)-apple-macosx14.0" \
    Tests/Driver/CaptureTests.swift -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist \
    -Xlinker Tools/AudioProbe-Info.plist -o "$capture"
before="$("$probe" defaults)"
echo "测试前默认设备 $before"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/micphone-probe.XXXXXX")"
cleanup() {
    local result=$? after
    for child in $(jobs -pr); do kill "$child" 2>/dev/null || true; done
    wait || true
    if [[ -f "$scratch/ready" ]]; then unlink "$scratch/ready"; fi
    rmdir "$scratch"
    after="$("$probe" defaults)" || exit 1
    echo "测试后默认设备 $after"
    if [[ "$before" != "$after" ]]; then
        echo "测试期间系统默认设备发生变化" >&2
        exit 1
    fi
    if [[ $result -eq 0 ]]; then echo "PASS Mic Phone 系统音频验证"; fi
    exit "$result"
}
trap cleanup EXIT

# Wait for actual callbacks, not a fixed delay. The first reader may have to
# wait for the user to respond to macOS's microphone permission prompt.
start_and_wait_for_audio() {
    : > "$scratch/ready"
    "$probe" "$@" > "$scratch/ready" &
    active=$!
    for ((i=0; i<1200; i++)); do
        if grep -q '^READY ' "$scratch/ready"; then return; fi
        if ! kill -0 "$active" 2>/dev/null; then break; fi
        sleep 0.1
    done
    echo "等待 $1 音频回调超时或进程已退出" >&2
    exit 1
}

echo "1. 先读后写，验证无信号、1 kHz 测试音和停写静音"
start_and_wait_for_audio capture cycle 6
"$probe" tone 2
wait "$active"
cat "$scratch/ready"

echo "2. 先写后读，验证两个 Core Audio 进程和 AVFoundation 同时收音"
start_and_wait_for_audio tone 8
"$probe" capture tone 2 &
reader=$!
"$capture" tone &
recorder=$!
"$probe" capture tone 2
wait "$reader"
wait "$recorder"
wait "$active"
cat "$scratch/ready"

echo "3. 所有客户端停止后重新打开输入，验证没有旧音"
"$probe" capture silence 1
"$capture" silence
