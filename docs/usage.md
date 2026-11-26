# Profiles and diagnostics

Open **Network profiles** from Home or Settings. Fresh setups use split tunnelling. A profile can select an exit node and match an exact Wi-Fi name. iOS also offers a mobile-data match.

Named Wi-Fi matches take priority over broader rules, followed by Default. Match names exactly, including case. A manual override takes priority until it expires or you resume automatic profiles. On macOS, enable Wi-Fi name access in Profiles if the name is unavailable. On iOS, Wi-Fi name access depends on the signed entitlement and the system’s permission checks.

| Setting | Effect |
| --- | --- |
| Split tunnel | Routes tailnet traffic through the VPN. Ordinary internet traffic stays on the local connection. |
| Exit node | Sends supported internet routes through the chosen peer. On iOS this covers IPv4. |
| Local LAN access | Lets local devices use the physical network where supported. Discovery and access can still depend on the network’s DNS and multicast configuration. |
| Network DNS | In split mode, uses the network resolver. Private Headscale names may require Headscale DNS. |

**Connectivity tests** checks public IPv4, public DNS, a private DNS name and peer reachability. **Check now** runs a health check. **Printer diagnostics** looks for Bonjour print services and can test reachability of an optional server and port without sending a print job.

During regular health checks the app contacts Cloudflare. Recovery may also use a Google DNS HTTPS probe on iOS or check the configured Headscale server. The app keeps recent recovery events locally. Sharing connection history is optional and uses diagnostic labels and times.

Admin features are optional. Use a Headscale administrator API key in Settings to enable them. Consider the permissions of the key before saving it to the device’s Keychain.
