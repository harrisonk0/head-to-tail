#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$1"
ios="$root/experiments/tsnet-probe/ios-stageb"
host="$ios/Host"
resources="$app/Contents/Resources"
ico="$(mktemp -d)"
trap 'rm -rf "$ico"' EXIT
mkdir -p "$resources" "$ico/H2TLogo.iconset"
logo="$host/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
cp "$logo" "$resources/H2TLogo.png"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$logo" --out "$ico/H2TLogo.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$logo" --out "$ico/H2TLogo.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ico/H2TLogo.iconset" -o "$resources/H2TLogo.icns"
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macos14.0" -parse-as-library -O \
    "$root/macos/HeadToTail.swift" "$host/HeadToTailApp.swift" "$host/AdminViews.swift" \
    "$host/AdminCredentials.swift" "$host/AdminStore.swift" "$host/HeadscaleAdminAPI.swift" \
    "$host/NetworkProfilesView.swift" "$host/IPhoneExtras.swift" "$host/ConnectivityProbe.swift" "$ios/PacketTunnel/ExitNodePolicy.swift" \
    -o "$app/Contents/MacOS/HeadToTailMac"
cp "$root/macos/Info.plist" "$app/Contents/Info.plist"
