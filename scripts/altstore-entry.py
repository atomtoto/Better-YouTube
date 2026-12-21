#!/usr/bin/env python3
"""Adds a published version to docs/altstore-source.json from an Alternative Distribution
Package, the notarized folder Apple hands back for AltStore PAL.

AltStore refuses an app whose entitlements or usage descriptions differ from its listing, so
both are read from the shipped IPA rather than written by hand. The version, the build number
and the minimum system come from there too.

    scripts/altstore-entry.py --source docs/altstore-source.json --adp build/adp \\
        --manifest-url https://…/manifest.json \\
        --asset-urls '{"manifest": "https://…/manifest.json", …}'

It is scripts/publish-altstore.sh that runs this, once the ADP is downloaded. Run on its own, it
rewrites the source in place and prints the entry it added. It reads signatures itself rather than
through codesign, so it runs on Linux as well as on a Mac.
"""

import argparse
import datetime
import json
import pathlib
import plistlib
import struct
import sys
import tempfile
import zipfile

# Every signed app carries these; they say who signed it, not what it can do.
INFRASTRUCTURE = {
    "application-identifier",
    "com.apple.developer.team-identifier",
    "get-task-allow",
}

FAT_MAGICS = {0xCAFEBABE: (20, ">II"), 0xCAFEBABF: (32, ">QQ")}
MACHO_HEADERS = {0xFEEDFACF: 32, 0xFEEDFACE: 28}
LC_CODE_SIGNATURE = 0x1D
SUPERBLOB_MAGIC = 0xFADE0CC0
ENTITLEMENTS_SLOT = 5
ENTITLEMENTS_MAGIC = 0xFADE7171


def fail(message):
    sys.exit(message)


def slices(data):
    """The Mach-O images of a binary: itself, or each architecture of a universal one."""
    magic = struct.unpack(">I", data[:4])[0]
    if magic not in FAT_MAGICS:
        return [data]
    size, layout = FAT_MAGICS[magic]
    count = struct.unpack(">I", data[4:8])[0]
    images = []
    for index in range(count):
        start = 8 + index * size
        offset, length = struct.unpack(layout, data[start + 8:start + 8 + struct.calcsize(layout)])
        images.append(data[offset:offset + length])
    return images


def signature_entitlements(image):
    """The XML entitlements in one Mach-O image's code signature; None when it is unsigned."""
    header = MACHO_HEADERS.get(struct.unpack("<I", image[:4])[0])
    if header is None:
        raise ValueError("not a little-endian Mach-O image")
    commands = struct.unpack("<I", image[16:20])[0]
    offset = header
    for _ in range(commands):
        command, size = struct.unpack("<II", image[offset:offset + 8])
        if command == LC_CODE_SIGNATURE:
            start, length = struct.unpack("<II", image[offset + 8:offset + 16])
            blob = image[start:start + length]
            magic, _, count = struct.unpack(">III", blob[:12])
            if magic != SUPERBLOB_MAGIC:
                raise ValueError("the code signature is not an embedded signature")
            for slot in range(count):
                kind, position = struct.unpack(">II", blob[12 + slot * 8:20 + slot * 8])
                if kind == ENTITLEMENTS_SLOT:
                    magic, size = struct.unpack(">II", blob[position:position + 8])
                    if magic != ENTITLEMENTS_MAGIC:
                        raise ValueError("the entitlements slot holds something else")
                    return plistlib.loads(blob[position + 8:position + size])
            # Signed, with no entitlements: an extension that needs none signs that way.
            return {}
        offset += size
    return None


def entitlements(bundle):
    """The entitlements a signed bundle carries, as a dictionary."""
    with (bundle / "Info.plist").open("rb") as handle:
        executable = bundle / plistlib.load(handle)["CFBundleExecutable"]
    try:
        found = [signature_entitlements(image) for image in slices(executable.read_bytes())]
    except (ValueError, struct.error, plistlib.InvalidFileException) as error:
        fail(f"Could not read the signature of {bundle.name}: {error}")
    signed = [item for item in found if item is not None]
    if not signed:
        fail(f"{bundle.name} is not signed.")
    return signed[0]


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
    """An .ipa is a zip archive holding Payload/<name>.app."""
    try:
        with zipfile.ZipFile(ipa) as archive:
            root = into.resolve()
            for member in archive.infolist():
                target = (into / member.filename).resolve()
                if target != root and root not in target.parents:
                    fail(f"{ipa.name} has an entry outside its folder: {member.filename}")
            archive.extractall(into)
    except zipfile.BadZipFile as error:
        fail(f"Could not unpack {ipa.name}: {error}")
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
