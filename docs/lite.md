# Head to Tail Lite

Lite is a separate iPhone and iPad app in the same Xcode project. It joins Headscale as its own device and gives the app’s tools a tailnet connection. Sign it as a regular iOS app. The target has a separate bundle ID, its own state, and no Packet Tunnel extension, App Group, or Wi-Fi entitlement.

## Build

```sh
bash tools/build-lite.sh
```

This creates `experiments/tsnet-probe/ios-stageb/dist/HeadToTailLite-iOS-unsigned.ipa`. The archive needs ordinary iOS signing before installation. The **HeadToTailLite** scheme can also be signed with Xcode after the Go archive has been built. Try a normally signed copy on a device before relying on the tools for everyday use.

## Connect and open tools

1. Enter an HTTPS Headscale URL in **Settings**, then tap **Connect to Headscale** on Home.
2. Approve the new Lite device using your usual Headscale registration flow.
3. Open a tool from Home, select a device, or tap one of its saved service links. Lite and the full app can be installed together and register separately.

| Tool | What it supports |
| --- | --- |
| **Browser** | Type an HTTP(S) URL or open a service link. Choose **Tailnet** for private sites, **Direct** for your normal internet route, or an approved **Exit** for browser traffic. Requires iOS or iPadOS 17. |
| **Files** | Browse SFTP and SMB2/3 folders, preview downloads, save to Files or upload from the system picker. SMB needs a share name and credentials for password-based NTLMv2 login. Existing remote files are protected from accidental overwrite. |
| **SSH** | Interactive terminal. Use a password, import a private key (with a passphrase if required), or select Tailscale SSH for a compatible peer and policy. Verify the SSH host fingerprint on first connection. Credentials used by these tools stay in the session. |
| **Remote desktop** | Connect directly to a VNC server with the credentials it requires, or open an existing tailnet Apache Guacamole gateway for RDP. The gateway handles RDP, including its credentials. Its embedded viewer requires iOS or iPadOS 17. |

Devices, pings, favourites and Headscale Admin share the full app’s views. Admin requires a reachable HTTPS management endpoint and a separate admin API key. Settings and credentials are stored per edition. If iOS suspends Lite, sessions may need to reconnect. Other apps continue using the device’s usual network.

## Development checks

```sh
(cd experiments/tsnet-probe && go test -race -tags h2tlite -run TestLiteRoutes -count=1 .)
bash experiments/tsnet-probe/ios-stageb/Tests/run-tests.sh
```

The Lite test uses two local userspace nodes. It covers MagicDNS, an exit and its authenticated SOCKS listener, route isolation, the VNC byte bridge, and a password-authenticated SFTP file round trip. Physical-device browser, desktop and file-picker validation is separate.

The terminal bundles [xterm.js 5.5.0](https://github.com/xtermjs/xterm.js/tree/5.5.0) and its Fit addon 0.10.0 from the respective npm releases. The VNC viewer bundles [noVNC 1.6.0 source](https://github.com/novnc/noVNC/tree/v1.6.0). Its unchanged `core/rfb.js` module and dependencies are bundled as ESM with esbuild 0.25.12 using an entry point that imports the default `RFB` export and assigns it to `window.LiteRFB`. The bundled components retain their [included licenses](../experiments/tsnet-probe/ios-stageb/Lite/Terminal).
