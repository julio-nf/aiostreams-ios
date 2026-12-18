#!/usr/bin/env python3
"""Writes the AltStore / SideStore source for the iPhone and iPad app, or with `tvos` last, the
AltStore-format source for the Apple TV app, which tvOS sideloaders (ATVLoadly, FlareStore) read.
The Apple TV app is Mickey's AIOStreamsTVOS (AIOStreamsTVOS/), built as the release's version from
v1.4.4 on: its source lists the IPA at hand alone, with the version and build number it says inside.

    scripts/altstore-source.py RELEASES.json OWNER/REPO TAG IPA OUT.json [tvos]

RELEASES.json is `gh api repos/OWNER/REPO/releases --paginate` (a list, or lists one after another).
The source lists every published release from v0.2.10 on that has AIOStreams.ipa, newest first:
earlier IPAs all said 0.2.0 inside, which AltStore would refuse as not the version it was told.
TAG's IPA is the file at IPA, whose size and SHA-256 are read from it. The workflow uploads OUT to
each release, so https://github.com/OWNER/REPO/releases/latest/download/altstore.json always names
the newest. Apple TV isn't listed: AltStore and SideStore install on iPhone and iPad only.
"""

import hashlib
import json
import plistlib
import re
import sys
import zipfile

FIRST = (0, 2, 10)
MIN_OS = "17.4"
TINT = "6152DF"

PLATFORMS = {
    "ios": {
        "asset": "AIOStreams.ipa",
        "bundle": "io.github.aiostreams-ios.app",
        "source": "AIOStreams for iOS",
        "identifier": "io.github.aiostreams-ios",
        "subtitle": "An unofficial iPhone and iPad port of AIOStreams.",
        "description": (
            "An unofficial iPhone and iPad port of the AIOStreams app. It runs AIOStreams' own "
            "web app over AetherEngine, with HDR10, HDR10+, Dolby Vision and Atmos, trailers, "
            "Picture in Picture and downloads. Not affiliated with AIOStreams or AetherEngine."
        ),
        "screenshots": ("iphone-home", "iphone-show", "iphone-movie", "iphone-versions"),
        "entitlements": [],
        "privacy": {
            "NSLocalNetworkUsageDescription": "AIOStreams connects to your server and streams on your local network.",
            "NSMicrophoneUsageDescription": "Voice search in the page's search field uses the microphone.",
        },
    },
    "tvos": {
        "asset": "AIOStreams-tvOS.ipa",
        "bundle": "io.github.aiostreams-ios.tv",
        "source": "AIOStreams for Apple TV",
        "identifier": "io.github.aiostreams-ios.tv",
        "subtitle": "An unofficial Apple TV app for AIOStreams.",
        "description": (
            "An unofficial Apple TV app for AIOStreams by mickey2266: the AIOStreams web app on tvOS, "
            "playing through AetherEngine, so tvOS does what it does for its own apps: Match Content's "
            "HDR10, HLG and Dolby Vision modes, and Dolby Atmos. It uses private tvOS APIs, so it can't "
            "go on the App Store. Not affiliated with AIOStreams or AetherEngine."
        ),
        "icon": "AIOStreamsTVOS/altstore/icon.png",
        "screenshots": (),
        # Top Shelf shares what's on with the app through this App Group.
        "entitlements": ["com.apple.security.application-groups"],
        "privacy": {
            "NSLocalNetworkUsageDescription": "AIOStreams connects to your server and streams on your local network.",
        },
    },
}


def releases_from(path):
    """`gh api --paginate` writes one JSON list per page, back to back."""
    text = open(path, encoding="utf-8").read()
    decoder = json.JSONDecoder()
    found, at = [], 0
    while at < len(text):
        while at < len(text) and text[at].isspace():
            at += 1
        if at >= len(text):
            break
        page, at = decoder.raw_decode(text, at)
        found.extend(page if isinstance(page, list) else [page])
    return found


def version_of(tag):
    match = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", tag or "")
    return tuple(int(part) for part in match.groups()) if match else None


def plain(notes):
    """Release notes as AltStore shows them: plain text, without Markdown's marks."""
    text = notes or ""
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    text = re.sub(r"^#+\s*", "", text, flags=re.M)
    text = text.replace("**", "").replace("`", "")
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def bundle_of(ipa):
    """The app's Info.plist in the IPA: its version and build number."""
    with zipfile.ZipFile(ipa) as archive:
        name = next(n for n in archive.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))
        return plistlib.loads(archive.read(name))


def main():
    releases_path, repo, tag, ipa, out = sys.argv[1:6]
    platform = PLATFORMS[sys.argv[6] if len(sys.argv) > 6 else "ios"]
    ASSET = platform["asset"]
    raw = f"https://raw.githubusercontent.com/{repo}/main"

    data = open(ipa, "rb").read()
    current = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}

    versions = []
    if platform is PLATFORMS["tvos"]:
        info = bundle_of(ipa)
        number = tuple(int(part) for part in info["CFBundleShortVersionString"].split("."))
        release = next((r for r in releases_from(releases_path) if r.get("tag_name") == tag), {})
        versions.append((number, {
            "version": info["CFBundleShortVersionString"],
            "buildVersion": info["CFBundleVersion"],
            "date": release.get("published_at") or release.get("created_at"),
            "localizedDescription": plain(release.get("body")),
            "downloadURL": f"https://github.com/{repo}/releases/download/{tag}/{ASSET}",
            "size": current["size"],
            "sha256": current["sha256"],
            "minOSVersion": MIN_OS,
        }))
    for release in ([] if versions else releases_from(releases_path)):
        number = version_of(release.get("tag_name"))
        if release.get("draft") or release.get("prerelease") or not number or number < FIRST:
            continue
        asset = next((a for a in release.get("assets", []) if a.get("name") == ASSET), None)
        is_current = release["tag_name"] == tag
        if not asset and not is_current:
            continue
        entry = {
            "version": ".".join(map(str, number)),
            "date": release.get("published_at") or release.get("created_at"),
            "localizedDescription": plain(release.get("body")),
            "downloadURL": f"https://github.com/{repo}/releases/download/{release['tag_name']}/{ASSET}",
            "size": current["size"] if is_current else asset["size"],
            "minOSVersion": MIN_OS,
        }
        if is_current:
            entry["sha256"] = current["sha256"]
        versions.append((number, entry))
    versions.sort(key=lambda pair: pair[0], reverse=True)

    icon = f"{raw}/{platform.get('icon', 'AIOStreams/Assets.xcassets/AppIcon.appiconset/icon-1024.png')}"
    source = {
        "name": platform["source"],
        "identifier": platform["identifier"],
        "subtitle": platform["subtitle"],
        "website": f"https://github.com/{repo}",
        "iconURL": icon,
        "tintColor": TINT,
        "apps": [
            {
                "name": "AIOStreams",
                "bundleIdentifier": platform["bundle"],
                "developerName": "aiostreams-ios",
                "subtitle": "Your AIOStreams server, played through AetherEngine.",
                "localizedDescription": platform["description"],
                "iconURL": icon,
                "tintColor": TINT,
                "category": "entertainment",
                "screenshots": [
                    f"{raw}/docs/screenshots/{name}.jpg"
                    for name in platform["screenshots"]
                ],
                "versions": [entry for _, entry in versions],
                "appPermissions": {
                    "entitlements": platform["entitlements"],
                    "privacy": platform["privacy"],
                },
            }
        ],
        "news": [],
    }
    with open(out, "w", encoding="utf-8") as handle:
        json.dump(source, handle, indent=2, ensure_ascii=False)
        handle.write("\n")
    print(f"{out}: {len(versions)} versions, newest {versions[0][1]['version'] if versions else 'none'}")


if __name__ == "__main__":
    main()
