#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
TMP="$(mktemp -d /private/tmp/h2t-tests.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
(cd "$REPO" && go test -race ./...)
(cd "$ROOT" && python3 tools/prepare_dns_engine.py "$TMP")
(cd "$ROOT" && go test -race -modfile="$TMP/headtotail.mod" ./...)
(cd "$ROOT" && go test -modfile="$TMP/headtotail.mod" tailscale.com/ipn/ipnlocal -run '^TestHeadToTail' -count=1)
TESTS="$ROOT/ios-stageb/Tests"
HOST="$ROOT/ios-stageb/Host"
TUNNEL="$ROOT/ios-stageb/PacketTunnel"
xcrun swiftc "$TUNNEL/RecoveryPolicy.swift" "$TESTS/RecoveryPolicyTests.swift" -o "$TMP/recovery-tests"
"$TMP/recovery-tests"
xcrun swiftc "$TUNNEL/ExitNodePolicy.swift" "$TESTS/ExitNodePolicyTests.swift" -o "$TMP/policy-tests"
"$TMP/policy-tests"
xcrun swiftc "$TUNNEL/TunnelNetworkSettings.swift" "$TESTS/TunnelNetworkSettingsTests.swift" -o "$TMP/dns-tests"
"$TMP/dns-tests"
xcrun swiftc "$HOST/ConnectivityProbe.swift" "$TESTS/ConnectivityProbeTests.swift" -o "$TMP/connectivity-tests"
"$TMP/connectivity-tests"
xcrun swiftc "$HOST/HeadscaleAdminAPI.swift" "$HOST/AdminCredentials.swift" "$TESTS/HeadscaleAdminAPITests.swift" -o "$TMP/admin-tests"
"$TMP/admin-tests"
xcrun swiftc -parse-as-library -emit-module -module-name HeadscaleAdminCore \
 "$HOST/HeadscaleAdminAPI.swift" "$HOST/AdminCredentials.swift" "$HOST/AdminStore.swift" \
 -emit-module-path "$TMP/HeadscaleAdminCore.swiftmodule"
echo 'All automated checks passed. Physical device/network validation is separate.'
