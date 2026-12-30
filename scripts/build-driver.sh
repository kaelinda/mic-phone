#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/build/driver"
bundle="$out/MicPhone.driver"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
plutil -lint Driver/Info.plist Tools/AudioProbe-Info.plist
flags=(-std=c++17 -mmacosx-version-min=14.0 -O2 -Wall -Wextra -Werror)
install -m 644 Driver/Info.plist "$bundle/Contents/Info.plist"
install -m 644 LICENSE "$bundle/Contents/Resources/LICENSE"
xcrun clang++ "${flags[@]}" -fno-exceptions -fno-rtti -fvisibility=hidden \
    -bundle Driver/Driver.cpp Driver/Properties.cpp -framework CoreFoundation \
    -Wl,-exported_symbol,_MicPhone_Create -o "$bundle/Contents/MacOS/MicPhone"
xcrun clang++ "${flags[@]}" Tools/MicPhoneAudioProbe.cpp -framework CoreAudio -framework CoreFoundation \
    -Wl,-sectcreate,__TEXT,__info_plist,Tools/AudioProbe-Info.plist -o "$out/MicPhoneAudioProbe"
for target in "$bundle" "$out/MicPhoneAudioProbe"; do
    codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --timestamp=none "$target"
    codesign --verify --strict "$target"
done
echo "$bundle"
