<img src="experiments/tsnet-probe/ios-stageb/Host/Assets.xcassets/AppIcon.appiconset/AppIcon.png" alt="Head to Tail logo" width="96" align="right">

# Head to Tail

Head to Tail is a native SwiftUI VPN client for self-hosted [Headscale](https://github.com/juanfont/headscale) networks. It uses [Tailscale’s Go engine](https://github.com/tailscale/tailscale) on iPhone, iPad and Mac.

[Download full VPN v0.5.0](https://github.com/harrisonk0/head-to-tail/releases/tag/v0.5.0) · [Install and build](docs/installation.md) · [Profiles and diagnostics](docs/usage.md) · [Architecture and tests](docs/development.md)

> [!IMPORTANT]
> **Regular AltStore Classic with a free Apple Account cannot install a working Head to Tail VPN.** The iPhone and iPad app needs the **Packet Tunnel Network Extension** and a **shared App Group**. Wi-Fi-based profiles also use **Access Wi-Fi Information**. Build and sign with a paid [Apple Developer Program](https://developer.apple.com/programs/enroll/) team, or check [FlareStore’s certificate options](https://flarestore.app/faq/#what-entitlements-are-included) and confirm that its provisioning profiles cover both bundles and the same App Group before buying. See the [iPhone and iPad signing guide](docs/installation.md#iphone-and-ipad).

## Head to Tail Lite

[Download Lite 0.1.3 preview](https://github.com/harrisonk0/head-to-tail/releases/tag/lite-v0.1.3) · [AltStore Classic source](https://raw.githubusercontent.com/harrisonk0/head-to-tail/main/altstore.json) · [Lite build and usage guide](docs/lite.md)

Lite is a separate iPhone and iPad app for in-app browsing, SSH, SFTP, SMB and direct VNC and RDP over Headscale. The unsigned Lite IPA uses ordinary iOS signing and carries traffic for its own tools. The special VPN signing requirements above apply to the full edition.

## Screenshots

The macOS app rendered with sample devices and network profiles.

| Home | Network profiles |
| --- | --- |
| ![Home shows connection health, the applied profile and route, traffic and pinned devices](docs/screenshots/mac-home.png) | ![Network Profiles shows the current route and configurable Wi-Fi profiles](docs/screenshots/mac-profiles.png) |

## Features

- Join your HTTPS Headscale server, then browse and ping tailnet devices. Pin favourites and add HTTPS service links.
- Match profiles to Wi-Fi networks and choose split tunnelling, an exit node, local network access or network DNS where supported.
- See the applied route, run connectivity and printer checks, and share recent recovery events.
- Enable optional Headscale administration with a separate API key stored in Keychain.
- Use the menu bar on macOS. On iOS, use VPN On Demand, with Connect, Pause and Apply Profile shortcuts on iOS 16 or later.

## Platforms

| Platform | Requirements |
| --- | --- |
| iPhone and iPad | iOS or iPadOS 15+. The unsigned IPA must be provisioned for the host app and packet tunnel before installation. |
| Mac | macOS 14+ on Apple silicon for the release build. The app uses a separate daemon that requires administrator setup. |

The iOS tunnel routes IPv4. Local LAN bypass while using an exit node requires iOS 27 or later. On both platforms, verify routes and DNS on your own network before relying on them. This is an independent project and has not had a security audit.

Head to Tail is available under the [BSD 3-Clause license](LICENSE). Upstream code and dependencies retain their own terms. See [third-party notices](licenses/README.md).
