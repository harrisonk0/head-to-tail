# Installation

Use an HTTPS Headscale server with a certificate your device trusts. In **Settings → Headscale server**, enter its URL, then choose **Connect** on Home. Follow the registration link and approve the device using your Headscale server’s registration flow.

## Mac

The release ZIP is an ad-hoc-signed, non-notarized Apple silicon build. You can also compile it locally with `bash macos/build.sh`. Quit other VPN clients while testing system routing.

1. Extract the ZIP and move **Head to Tail.app** to **Applications**.
2. Open Terminal in the extracted folder. For a first install, install the bundled daemon and service definition. Review the [launchd plist](../macos/dev.headtotail.engine.plist) before loading it.

   ```sh
   sudo install -d -o root -g admin -m 0750 /var/db/head-to-tail
   sudo install -d -o root -g wheel -m 0700 /var/db/head-to-tail/state
   sudo install -o root -g wheel -m 0755 \
     "/Applications/Head to Tail.app/Contents/MacOS/tailscaled" \
     /Library/PrivilegedHelperTools/dev.headtotail.tailscaled
   sudo install -o root -g wheel -m 0644 \
     dev.headtotail.engine.plist /Library/LaunchDaemons/dev.headtotail.engine.plist
   sudo launchctl bootstrap system /Library/LaunchDaemons/dev.headtotail.engine.plist
   ```

3. Open the app. If macOS blocks the non-notarized download, the source build is available. If the app reports a socket permission error, verify that your Mac account is an administrator and that the daemon is running.

Use the menu bar icon to reopen the window or change your exit node. Closing the window keeps the service running. To stop the service and its routes, disconnect in the app, then run `sudo launchctl bootout system/dev.headtotail.engine`. The state directory holds the existing node identity for a later restart.

For an existing install, preserve the state directory when updating. A UI-only update can replace the app bundle while the separately installed daemon stays running. When replacing the daemon itself, stop its launchd service first and then repeat the installation commands.

## iPhone and iPad

The release contains an unsigned ARM64 IPA for iOS and iPadOS 15 or later. It contains both the application and packet tunnel. A compatible Apple developer team and provisioning profiles are required before installation.

To build and sign with Xcode:

1. Run `bash tools/build-ios.sh` to compile the Go archive and unsigned app.
2. Set `H2T_BUNDLE_ID` and `H2T_APP_GROUP` to identifiers registered to your team in the Xcode project’s build settings. The extension bundle ID appends `.PacketTunnel`.
3. Choose your team for both targets. Provision the Packet Tunnel capability, a shared App Group for both targets and Access Wi-Fi Information for Wi-Fi-name matching. Keep the `H2TAppGroup` value in both Info.plists aligned with the entitlements.
4. Select a provisioned device and run from Xcode. Use the same identifiers and signing team when updating an existing install so iOS can retain its data.

Never include a provisioning profile, signing key or device registration in a shareable build.
