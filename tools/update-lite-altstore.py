#!/usr/bin/env python3
"""Add a tested Lite IPA to the public AltStore Classic source."""
import argparse
from datetime import date
import json
from pathlib import Path
import plistlib
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "altstore.json"
REPO = "https://github.com/harrisonk0/head-to-tail"
ICON = ("https://raw.githubusercontent.com/harrisonk0/head-to-tail/main/"
        "experiments/tsnet-probe/ios-stageb/Host/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
BUNDLE = "dev.headtotail.ios.lite"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--release-date", required=True, type=date.fromisoformat)
    parser.add_argument("--changes", required=True)
    args = parser.parse_args()

    with zipfile.ZipFile(args.ipa) as ipa:
        names = ipa.namelist()
        if any("/PlugIns/" in name or name.endswith("/embedded.mobileprovision")
               or "/_CodeSignature/" in name for name in names):
            raise SystemExit("Expected the unsigned Lite app without extensions.")
        info = plistlib.loads(ipa.read("Payload/HeadToTailLite.app/Info.plist"))

    if info["CFBundleIdentifier"] != BUNDLE:
        raise SystemExit("IPA bundle identifier does not match Head to Tail Lite.")
    version = info["CFBundleShortVersionString"]
    if args.ipa.name != f"HeadToTailLite-{version}-unsigned.ipa":
        raise SystemExit("Use the public release asset filename.")

    source = json.loads(SOURCE.read_text()) if SOURCE.exists() else {
        "name": "Head to Tail Lite",
        "subtitle": "Headscale tools for iPhone and iPad",
        "description": "Preview builds of Head to Tail Lite for AltStore Classic.",
        "iconURL": ICON,
        "website": REPO,
        "tintColor": "#52E0C7",
        "apps": [{
            "name": "Head to Tail Lite",
            "bundleIdentifier": BUNDLE,
            "developerName": "Head to Tail contributors",
            "subtitle": "Headscale browser and remote access tools",
            "localizedDescription": (
                "Join Headscale as a separate device and use an in-app browser, SSH, "
                "SFTP, SMB, VNC and RDP. This preview uses ordinary iOS signing. "
                "The browser requires iOS or iPadOS 17 or later."
            ),
            "iconURL": ICON,
            "tintColor": "#52E0C7",
            "category": "utilities",
            "versions": [],
        }],
    }
    app, = source["apps"]
    if app["bundleIdentifier"] != BUNDLE:
        raise SystemExit("Unexpected app in the existing source.")
    app["appPermissions"] = {
        "entitlements": [],
        "privacy": {key: value for key, value in info.items() if key.endswith("UsageDescription")},
    }
    entry = {
        "version": version,
        "buildVersion": info["CFBundleVersion"],
        "date": args.release_date.isoformat(),
        "localizedDescription": args.changes,
        "downloadURL": f"{REPO}/releases/download/lite-v{version}/{args.ipa.name}",
        "size": args.ipa.stat().st_size,
        "minOSVersion": info["MinimumOSVersion"],
    }
    app["versions"] = [entry] + [
        previous for previous in app["versions"]
        if (previous["version"], previous.get("buildVersion")) != (version, info["CFBundleVersion"])
    ]
    SOURCE.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
