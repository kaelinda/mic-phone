#!/bin/bash
# Package only the driver which passed the direct CFPlugIn tests.
set -euo pipefail
umask 022
cd "$(dirname "$0")/.."
scripts/test-driver.sh
out="$PWD/build/driver"
stage="$(mktemp -d "$PWD/build/driver-checks/package.XXXXXX")"
trap 'find "$stage" -depth -delete' EXIT
root="$stage/root"
mkdir "$root"
ditto --noextattr --noqtn "$out/MicPhone.driver" "$root/MicPhone.driver"
codesign --verify --strict "$root/MicPhone.driver"
version="$(plutil -extract CFBundleShortVersionString raw Driver/Info.plist)"
pkg="$stage/MicPhoneDriver.pkg"
pkgbuild --analyze --root "$root" "$stage/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/components.plist"
pkgbuild --root "$root" --component-plist "$stage/components.plist" --ownership recommended \
    --identifier local.micphone.driver --version "$version" \
    --install-location /Library/Audio/Plug-Ins/HAL "$pkg"
pkgutil --expand-full "$pkg" "$stage/check"
lsbom "$stage/check/Bom" | awk '$3 != "0/0" {exit 1} END {if (!NR) exit 1}'
codesign --verify --strict "$stage/check/Payload/MicPhone.driver"
diff -r "$root" "$stage/check/Payload"
mv "$pkg" "$out/MicPhoneDriver.pkg"
echo "PASS payload, root:wheel, code signature"
echo "$out/MicPhoneDriver.pkg"
