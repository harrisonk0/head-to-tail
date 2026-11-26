# Development

Use macOS with Xcode, Go 1.27.3 or the Go toolchain in the module, and Python 3.

- `experiments/tsnet-probe/ios-stageb/Host` contains shared SwiftUI screens and the iOS VPN manager.
- `experiments/tsnet-probe/ios-stageb/PacketTunnel` owns iOS route configuration, recovery, packet forwarding and profiles.
- `experiments/tsnet-probe` builds the Go networking library and C bridge. The build prepares a temporary copy of the pinned Tailscale engine with a Headscale DNS fallback patch.
- `macos` contains the Mac controller, menu bar and build files. Its daemon uses a Unix socket and maintains the VPN independently of the SwiftUI window.

```sh
bash experiments/tsnet-probe/ios-stageb/Tests/run-tests.sh
bash tools/build-ios.sh
bash macos/build.sh
```

The tests cover routing and DNS, profile matching and migration, recovery, and the Headscale admin API. Mac builds also run regression tests for the Darwin exit routes. For physical tests, verify private DNS, a peer ping, public IP, exit-node changes and network transitions separately.
