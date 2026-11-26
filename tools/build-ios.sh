#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
module="$root/experiments/tsnet-probe"
project="$module/ios-stageb"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat > "$work/clang-ios" <<'CLANG'
#!/bin/bash
exec "$(xcrun --sdk iphoneos --find clang)" -arch arm64 \
    -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -miphoneos-version-min=15.0 "$@"
CLANG
chmod +x "$work/clang-ios"
mkdir -p "$module/build/ios-arm64" "$project/dist"
(
    cd "$module"
    python3 tools/prepare_dns_engine.py "$work"
    GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC="$work/clang-ios" \
        go build -trimpath -modfile="$work/headtotail.mod" -buildmode=c-archive \
        -o build/ios-arm64/libheadtotail.a .
)
xcrun xcodebuild -project "$project/HeadToTail.xcodeproj" -scheme HeadToTail \
    -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$project/DerivedData" CODE_SIGNING_ALLOWED=NO build

app="$project/DerivedData/Build/Products/Release-iphoneos/HeadToTail.app"
mkdir "$work/Payload"
ditto "$app" "$work/Payload/HeadToTail.app"
test -d "$work/Payload/HeadToTail.app/PlugIns/PacketTunnel.appex"
output="$project/dist/HeadToTail-iOS-unsigned.ipa"
(cd "$work" && ditto -c -k --keepParent Payload "$output")
printf '%s\n' "$output"
