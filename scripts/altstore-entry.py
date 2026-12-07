#!/usr/bin/env python3
"""Adds a published version to docs/altstore-source.json from an Alternative Distribution
Package, the notarized folder Apple hands back for AltStore PAL.

AltStore refuses an app whose entitlements or usage descriptions differ from its listing, so
both are read from the shipped IPA rather than written by hand. The version, the build number
and the minimum system come from there too.

    scripts/altstore-entry.py --source docs/altstore-source.json --adp build/adp \\
        --manifest-url https://…/manifest.json \\
        --asset-urls '{"manifest": "https://…/manifest.json", …}'

It is scripts/release-altstore.sh that runs this, once the ADP is uploaded. Run on its own, it
rewrites the source in place and prints the entry it added.
"""

import argparse
import datetime
import json
import pathlib
import plistlib
import subprocess
import sys
import tempfile

# Every signed app carries these; they say who signed it, not what it can do.
INFRASTRUCTURE = {
    "application-identifier",
    "com.apple.developer.team-identifier",
    "get-task-allow",
}


def fail(message):
    sys.exit(message)


def entitlements(bundle):
    """The entitlements a signed bundle carries, as a dictionary."""
    result = subprocess.run(
        ["codesign", "-d", "--entitlements", ":-", str(bundle)],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        fail(f"Could not read the entitlements of {bundle.name}: {result.stderr.strip()}")
    # An extension with no entitlements of its own is normal: it signs with none.
    if not result.stdout.strip():
        return {}
    return plistlib.loads(result.stdout.encode())


def bundles(payload):
    """The app, its extensions and the watch app — everything AltStore checks permissions on."""
    found = [payload]
    found += sorted(payload.rglob("*.appex"))
    found += [path for path in sorted(payload.rglob("*.app")) if path != payload]
    return found


def permission_keys(payload):
    keys = set()
    for bundle in bundles(payload):
        keys.update(entitlements(bundle))
    return sorted(keys - INFRASTRUCTURE)


def usage_descriptions(payload):
    """The usage descriptions iOS shows, exactly as the bundle declares them."""
    descriptions = {}
    for bundle in bundles(payload):
        info = bundle / "Info.plist"
        if not info.exists():
            continue
        with info.open("rb") as handle:
            entries = plistlib.load(handle)
        for key, value in entries.items():
            if not key.endswith("UsageDescription") or not isinstance(value, str):
                continue
            if descriptions.setdefault(key, value) != value:
                fail(f"{key} says two different things in {bundle.name}.")
    return descriptions


def unpack(ipa, into):
    result = subprocess.run(["ditto", "-x", "-k", str(ipa), str(into)], capture_output=True, text=True)
    if result.returncode != 0:
        fail(f"Could not unpack {ipa.name}: {result.stderr.strip()}")
    payload = into / "Payload"
    apps = sorted(payload.glob("*.app")) if payload.exists() else []
    if len(apps) != 1:
        fail(f"{ipa.name} has no single Payload/*.app.")
    return apps[0]


def read_adp(path):
    manifests = list(path.rglob("manifest.json"))
    if len(manifests) != 1:
        fail(f"Expected one manifest.json in {path}, found {len(manifests)}. Is this a whole ADP?")
    root = manifests[0].parent
    signature = root / "signature"
    if not signature.exists():
        fail(f"{root} has no signature next to its manifest.json.")
    variants = sorted(root.rglob("*.ipa"))
    if not variants:
        fail(f"{root} has no variant .ipa: there is nothing to install.")
    return manifests[0], variants


def main():
    parser = argparse.ArgumentParser(description="Adds an ADP to the AltStore source.")
    parser.add_argument("--source", required=True, help="docs/altstore-source.json")
    parser.add_argument("--adp", required=True, help="the downloaded, unpacked ADP folder")
    parser.add_argument("--manifest-url", required=True, help="where the ADP's manifest.json is hosted")
    parser.add_argument("--asset-urls", required=True, help="JSON object mapping each ADP file to its URL")
    parser.add_argument("--marketplace-id", help="the app's Apple ID, once App Store Connect gives it one")
    parser.add_argument("--notes", help="what is new, shown on the store page")
    arguments = parser.parse_args()

    source_path = pathlib.Path(arguments.source)
    source = json.loads(source_path.read_text(encoding="utf-8"))
    if not source.get("apps"):
        fail("The source has no apps.")
    app = source["apps"][0]

    _, variants = read_adp(pathlib.Path(arguments.adp))
    # The largest variant is the one a phone installs; it is also the size worth showing.
    variant = max(variants, key=lambda path: path.stat().st_size)

    with tempfile.TemporaryDirectory() as temporary:
        payload = unpack(variant, pathlib.Path(temporary))
        with (payload / "Info.plist").open("rb") as handle:
            info = plistlib.load(handle)
        bundle_id = info["CFBundleIdentifier"]
        version = info["CFBundleShortVersionString"]
        build = info["CFBundleVersion"]
        minimum = info.get("MinimumOSVersion")
        keys = permission_keys(payload)
        privacy = usage_descriptions(payload)

    if bundle_id != app.get("bundleIdentifier"):
        fail(f"The ADP ships {bundle_id}, but the source lists {app.get('bundleIdentifier')}.")

    assets = json.loads(arguments.asset_urls)
    for name, url in assets.items():
        if not url.startswith("https://"):
            fail(f"assetURLs.{name} is not an https URL.")

    versions = [entry for entry in app.get("versions", [])
                if (entry.get("version"), entry.get("buildVersion")) != (version, build)]
    if not arguments.notes and versions:
        fail("--notes is required: an update without release notes tells users nothing.")

    entry = {
        "version": version,
        "buildVersion": build,
        "date": datetime.datetime.now(datetime.timezone.utc).date().isoformat(),
        "localizedDescription": arguments.notes or "First AltStore PAL release.",
        "downloadURL": arguments.manifest_url,
        "assetURLs": assets,
        "size": variant.stat().st_size,
    }
    if minimum:
        entry["minOSVersion"] = minimum

    versions.insert(0, entry)
    app["versions"] = versions
    app["appPermissions"] = {"entitlements": keys, "privacy": privacy}
    if arguments.marketplace_id:
        app["marketplaceID"] = arguments.marketplace_id

    source_path.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps(entry, indent=2))


if __name__ == "__main__":
    main()
