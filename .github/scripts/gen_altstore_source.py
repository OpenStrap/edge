#!/usr/bin/env python3
"""Generate an AltStore-format source (apps.json) describing the just-built
unsigned .ipa, so sideload users can subscribe to a URL and get update
notifications instead of manually checking Releases.

Reads the real Info.plist baked into the .ipa (bundle id, version, min OS)
instead of re-parsing pubspec.yaml separately, so this can never drift from
what actually shipped.

Usage: gen_altstore_source.py <path-to-ipa> <output-path> <repo> <tag>
  repo: "owner/name" (for the release download URL)
  tag:  the git tag being released, e.g. "v0.9.29"
"""
import datetime
import json
import os
import plistlib
import sys
import zipfile


def read_info_plist(ipa_path: str) -> dict:
    with zipfile.ZipFile(ipa_path) as z:
        info_plist_names = [
            n for n in z.namelist()
            if n.startswith("Payload/") and n.endswith(".app/Info.plist")
            and n.count("/") == 2  # the app's own Info.plist, not a nested extension's
        ]
        if not info_plist_names:
            raise SystemExit(f"no app Info.plist found inside {ipa_path}")
        with z.open(info_plist_names[0]) as f:
            return plistlib.load(f)


def main() -> None:
    if len(sys.argv) != 5:
        raise SystemExit(f"usage: {sys.argv[0]} <ipa> <out.json> <owner/repo> <tag>")
    ipa_path, out_path, repo, tag = sys.argv[1:5]

    info = read_info_plist(ipa_path)
    bundle_id = info["CFBundleIdentifier"]
    version = info["CFBundleShortVersionString"]
    min_os = info.get("MinimumOSVersion", "15.0")
    size = os.path.getsize(ipa_path)
    ipa_filename = os.path.basename(ipa_path)
    download_url = f"https://github.com/{repo}/releases/download/{tag}/{ipa_filename}"
    date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT00:00:00Z")
    # SideStore/AltStore decode iconURL as a REQUIRED URL on each app (and read
    # it on the source too), and reject the WHOLE source when an app omits it
    # (#1138) — so subscribing silently fails and update notifications never
    # arrive. Use the app's own 1024px icon, pinned to this release's tag so it
    # matches the shipped build and does not drift or 404 as main moves on.
    icon_url = (f"https://raw.githubusercontent.com/{repo}/{tag}/"
                "ios/Runner/Assets.xcassets/AppIcon.appiconset/"
                "Icon-App-1024x1024@1x.png")
    # The canonical subscribe URL; some sideloaders expect it on the source.
    source_url = (f"https://github.com/{repo}/releases/latest/download/"
                  f"{os.path.basename(out_path)}")

    source = {
        "name": "OpenStrap Edge",
        "identifier": f"{bundle_id}.altstore-source",
        "sourceURL": source_url,
        "iconURL": icon_url,
        "apps": [
            {
                "name": "OpenStrap Edge",
                "bundleIdentifier": bundle_id,
                "developerName": "OpenStrap",
                "iconURL": icon_url,
                "subtitle": "A health app for your wearables",
                "localizedDescription": (
                    "Open-source, local-first health app for your wearables. "
                    "No subscription, no fees, private by default. "
                    "Not affiliated with any wearable maker. "
                    "Unsigned sideload build — see IOS_SIDELOAD.md."
                ),
                "size": size,
                "versions": [
                    {
                        "version": version,
                        "date": date,
                        "localizedDescription": f"OpenStrap Edge {version}. See the GitHub release notes for details.",
                        "downloadURL": download_url,
                        "size": size,
                        "minOSVersion": min_os,
                    }
                ],
            }
        ],
    }

    with open(out_path, "w") as f:
        json.dump(source, f, indent=2)
        f.write("\n")
    print(f"wrote {out_path}: {bundle_id} {version}, {size} bytes, min iOS {min_os}")


if __name__ == "__main__":
    main()
