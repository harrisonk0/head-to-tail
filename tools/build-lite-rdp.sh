#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
module="$root/experiments/tsnet-probe"
work="$module/build/rdp"
out="$module/build/ios-lite"
mkdir -p "$work" "$out"
jobs="${H2T_BUILD_JOBS:-6}"

checkout() {
    local directory="$1" url="$2" tag="$3" revision="$4"
    if [[ ! -d "$directory/.git" ]]; then
        git clone --depth 1 --branch "$tag" "$url" "$directory"
    fi
    [[ "$(git -C "$directory" rev-parse HEAD)" == "$revision" ]] || {
        printf 'Unexpected revision of %s\n' "$directory" >&2
        exit 1
    }
}

checkout "$work/openssl" https://github.com/openssl/openssl.git openssl-3.5.7 8cf17aaeb4599f8af87fefd810b5b5fee90fe69e
checkout "$work/freerdp" https://github.com/FreeRDP/FreeRDP.git 3.28.0 5370fb26fbf034ecd11d3026b6ad639b5fff493f

if [[ ! -f "$work/ssl/usr/local/lib/libssl.a" ]]; then
    (
        cd "$work/openssl"
        ./Configure ios64-xcrun no-shared no-tests no-apps no-module no-dso \
            --prefix=/usr/local --libdir=lib -miphoneos-version-min=15.0
        make -j"$jobs" build_sw
        make install_sw DESTDIR="$work/ssl"
    )
fi

ssl="$work/ssl/usr/local"
cmake -S "$work/freerdp" -B "$work/freerdp-ios" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$work/install" -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DOPENSSL_ROOT_DIR="$ssl" -DOPENSSL_USE_STATIC_LIBS=ON \
    -DOPENSSL_INCLUDE_DIR="$ssl/include" -DOPENSSL_SSL_LIBRARY="$ssl/lib/libssl.a" \
    -DOPENSSL_CRYPTO_LIBRARY="$ssl/lib/libcrypto.a" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DWITH_SAMPLE=OFF \
    -DWITH_SERVER=OFF -DWITH_SERVER_INTERFACE=OFF -DWITH_CLIENT=OFF \
    -DWITH_CLIENT_COMMON=OFF -DWITH_CHANNELS=OFF -DWITH_PROXY=OFF \
    -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_OPENH264=OFF -DWITH_CAIRO=OFF \
    -DWITH_X11=OFF -DWITH_PCSC=OFF -DWITH_CUPS=OFF -DWITH_ICU=OFF \
    -DWITH_KERBEROS=OFF -DWITH_JSON_DISABLED=ON -DWITH_MANPAGES=OFF
cmake --build "$work/freerdp-ios" --parallel "$jobs"
cmake --install "$work/freerdp-ios"

xcrun --sdk iphoneos clang -std=c11 -O2 -arch arm64 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -miphoneos-version-min=15.0 -I"$work/install/include/freerdp3" \
    -I"$work/install/include/winpr3" -I"$ssl/include" \
    -ffile-prefix-map="$root"=. -c "$module/ios-stageb/Lite/RDP/RDPClient.c" -o "$work/RDPClient.o"
for component in RDPSessionView RDPCursor AdvancedKeyboardView; do
    xcrun --sdk iphoneos clang -O2 -arch arm64 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
        -miphoneos-version-min=15.0 -I"$work/install/include/freerdp3" \
        -I"$work/install/include/winpr3" -ffile-prefix-map="$root"=. \
        -c "$module/ios-stageb/Lite/RDP/Upstream/$component.m" -o "$work/$component.o"
done
mkdir -p "$out/FreeRDPKeyboard"
cp "$work/freerdp/client/iOS/Resources/"icon_key_*.png \
    "$work/freerdp/client/iOS/Resources/keyboard_button_background.png" "$out/FreeRDPKeyboard/"
xcrun libtool -static -o "$out/libheadtotailliterdp.a" "$work/RDPClient.o" "$work/RDPSessionView.o" "$work/RDPCursor.o" "$work/AdvancedKeyboardView.o" \
    "$work/install/lib/libfreerdp3.a" "$work/install/lib/libwinpr3.a" \
    "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a"
