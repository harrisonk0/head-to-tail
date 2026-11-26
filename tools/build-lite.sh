#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
module="$root/experiments/tsnet-probe"
project="$module/ios-stageb"
work="$(mktemp -d "$module/.ios-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT

cat > "$work/clang-ios" <<'CLANG'
#!/bin/bash
exec "$(xcrun --sdk iphoneos --find clang)" -arch arm64 \
    -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -miphoneos-version-min=15.0 "$@"
CLANG
chmod +x "$work/clang-ios"
mkdir -p "$module/build/ios-lite" "$project/dist"
(
    cd "$module"
    python3 tools/prepare_dns_engine.py "$work"
    engines=("$work"/tailscale-*)
    engine="${engines[0]#"$module"/}"
    # Go's build info records replacements. Keep them relative to this module.
    go mod edit -modfile="$work/headtotail.mod" \
        -replace="tailscale.com=./$engine" -replace="headtotail.dev/stagea=../.."
    GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC="$work/clang-ios" \
        go build -tags h2tlite -trimpath -modfile="$work/headtotail.mod" -buildmode=c-archive \
        -o build/ios-lite/libheadtotaillite.a .
)
xcrun xcodebuild -project "$project/HeadToTail.xcodeproj" -scheme HeadToTailLite \
    -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$project/DerivedData/Lite" CODE_SIGNING_ALLOWED=NO build

app="$project/DerivedData/Lite/Build/Products/Release-iphoneos/HeadToTailLite.app"
mkdir "$work/Payload"
ditto "$app" "$work/Payload/HeadToTailLite.app"
# Remove local debug paths from the binaries that ship in the unsigned archive.
xcrun strip -S "$work/Payload/HeadToTailLite.app/HeadToTailLite"
output="$project/dist/HeadToTailLite-iOS-unsigned.ipa"
(cd "$work" && ditto -c -k --keepParent Payload "$output")
printf '%s\n' "$output"
