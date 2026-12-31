#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# A local pin survives a clean build and keeps personal signing data out of Git.
pin="$HOME/.config/mic-phone/mac-signing-identity"
pinned=""
if [[ -f "$pin" ]]; then
    pinned="$(cat "$pin")"
    if [[ ! "$pinned" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "无效的签名配置。请在 $pin 中填写一个 Apple Development 证书的 40 位 SHA-1 指纹。" >&2
        exit 1
    fi
fi

# A common name can refer to multiple certificates. Only sign by exact fingerprint.
identity="$(security find-identity -v -p codesigning |
    awk -F '"' -v pin="$pinned" -v requested="${CODE_SIGN_IDENTITY:-}" '
        $2 ~ /^Apple Development: / && $3 == "" {
            split($1, fields, " ")
            hash = toupper(fields[2])
            if (pin != "" && hash != toupper(pin)) next
            if (requested == "" || requested == $2 || toupper(requested) == hash) print hash
        }' | sort -u)"
if [[ ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo "没有匹配到唯一的 Apple Development 签名身份。请运行 security find-identity -v -p codesigning 查看可用证书。" >&2
    echo "首次选择请运行 CODE_SIGN_IDENTITY=证书的40位指纹 ./scripts/build-app.sh。已有配置请核对 $pin 和 CODE_SIGN_IDENTITY。" >&2
    exit 1
fi

swift build -c release --product MicPhone
bin="$(swift build -c release --show-bin-path)"
# Build and test the matching driver locally. Only the user launches Installer.
CODE_SIGN_IDENTITY="$identity" scripts/package-driver.sh
mkdir -p build
stage="$(mktemp -d "$PWD/build/.mac-app.XXXXXX")"
destination="$PWD/build/Mic Phone.app"
cleanup() {
    if [[ -d "$stage/previous.app" && ! -e "$destination" ]]; then
        mv "$stage/previous.app" "$destination" || return
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
app="$stage/Mic Phone.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/MicPhone.iconset"
install -m 755 "$bin/MicPhone" "$app/Contents/MacOS/MicPhone"
install -m 644 LICENSE "$app/Contents/Resources/LICENSE"
install -m 644 build/driver/MicPhoneDriver.pkg "$app/Contents/Resources/MicPhoneDriver.pkg"
swift scripts/make-icon.swift "$stage/MicPhone.iconset"
iconutil -c icns "$stage/MicPhone.iconset" -o "$app/Contents/Resources/MicPhone.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>MicPhone</string>
    <key>CFBundleIdentifier</key><string>local.micphone.mac</string>
    <key>CFBundleName</key><string>Mic Phone</string>
    <key>CFBundleDisplayName</key><string>Mic Phone</string>
    <key>CFBundleIconFile</key><string>MicPhone</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.6.0</string>
    <key>CFBundleVersion</key><string>17</string>
    <key>NSLocalNetworkUsageDescription</key><string>在局域网内连接已配对的 iPhone，接收按键操作和麦克风音频。使用网络检测时检查本地网关响应。</string>
    <key>NSBonjourServices</key><array><string>_micphone._tcp</string></array>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
driverVersion="$(plutil -extract CFBundleShortVersionString raw build/driver/MicPhone.driver/Contents/Info.plist)"
plutil -insert MicPhoneDriverVersion -string "$driverVersion" "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict -R="identifier \"local.micphone.mac\" and anchor apple generic and certificate leaf = H\"$identity\"" "$app"
codesign --display --extract-certificates="$stage/cert" "$app"
security verify-cert -L -p codeSign -c "$stage/cert0" -c "$stage/cert1"
if [[ -z "$pinned" ]]; then
    mkdir -p "$(dirname "$pin")"
    (set -C; printf '%s\n' "$identity" > "$pin")
fi

if [[ -d "$destination" ]]; then mv "$destination" "$stage/previous.app"; fi
mv "$app" "$destination"
printf 'Apple Development 签名已验证（%s…）\n%s\n' "${identity:0:8}" "$destination"
