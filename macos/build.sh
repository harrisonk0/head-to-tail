#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/macos/dist"
mkdir -p "$out"
stage="$(mktemp -d "$out/.build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Head to Tail.app"
bin="$app/Contents/MacOS"
mkdir -p "$bin"
# Reuse Head to Tail’s Headscale DNS compatibility fixes in a throwaway engine
# copy. The Mac route patch is applied only to this build.
(cd "$root/experiments/tsnet-probe" && python3 tools/prepare_dns_engine.py "$stage/engine")
engines=("$stage"/engine/tailscale-*)
engine="${engines[0]}"
(
    cd "$engine"
    patch -s -p1 < "$root/macos/exit-routes.patch"
    cp "$root/macos/exit_routes_test.go.txt" wgengine/router/osrouter/headtotail_exit_routes_test.go
    go test ./wgengine/router/osrouter ./ipn/ipnlocal -run '^TestHeadToTail' -count=1
    go build -trimpath -o "$bin/" ./cmd/tailscale ./cmd/tailscaled
)
mkdir -p "$app/Contents/Resources"
cp "$engine/LICENSE" "$app/Contents/Resources/Tailscale-LICENSE"
bash "$root/macos/build-ui.sh" "$app"
codesign --force --sign - "$bin/tailscale"
codesign --force --sign - "$bin/tailscaled"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ -e "$out/Head to Tail.app" ]]; then
    /usr/bin/ditto "$app" "$out/Head to Tail.app"
else
    mv "$app" "$out/Head to Tail.app"
fi
codesign --verify --deep --strict "$out/Head to Tail.app"
printf '%s\n' "$out/Head to Tail.app"
