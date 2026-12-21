#!/usr/bin/env python3
"""The Developer ID provisioning profile the Mac release is signed with, and the entitlements it grants.

macOS gives iCloud, push and the data-protection keychain (where the Google sign-in is kept) only to
an app that embeds a profile allowing them, and refuses to launch one signed for more than its
profile allows. Both mistakes are caught here, before anything is built or published.

    mac-profile.py prepare --bundle-id … --team … --container … --entitlements <source> \\
        --output <folder> [profile or folder of profiles …]
    mac-profile.py check-certificate <profile> <certificate.cer>

`prepare` picks the newest profile that fits and writes embedded.provisionprofile and
entitlements.plist (the source with its placeholders filled in) to the folder.
"""

import argparse
import datetime
import pathlib
import plistlib
import re
import sys


def read(data):
    """The property list a profile carries in clear inside its signed envelope."""
    start, end = data.find(b"<?xml"), data.rfind(b"</plist>")
    if start < 0 or end < 0:
        return None
    try:
        return plistlib.loads(data[start:end + len(b"</plist>")])
    except Exception:
        return None


def problems(profile, bundle_id, team, container, now=None):
    """Why this profile can't sign the release; empty when it can."""
    granted = profile.get("Entitlements", {})
    now = now or datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    found = []
    if not profile.get("ProvisionsAllDevices") or "OSX" not in profile.get("Platform", []):
        found.append("it is not a Developer ID profile for the Mac")
    identifier = granted.get("com.apple.application-identifier")
    if identifier != f"{team}.{bundle_id}":
        found.append(f"it is for {identifier}, not {team}.{bundle_id}")
    if profile.get("ExpirationDate", now) <= now:
        found.append("it has expired")
    if container not in granted.get("com.apple.developer.icloud-container-identifiers", []):
        found.append(f"it doesn't allow the iCloud container {container}")
    services = granted.get("com.apple.developer.icloud-services", [])
    if services != "*" and "CloudKit" not in services:
        found.append("it doesn't allow CloudKit")
    environments = granted.get("com.apple.developer.icloud-container-environment", [])
    if "Production" not in ([environments] if isinstance(environments, str) else environments):
        found.append("it doesn't allow iCloud in production")
    if granted.get("com.apple.developer.aps-environment") != "production":
        found.append("it doesn't allow push notifications in production")
    groups = granted.get("keychain-access-groups", [])
    if not {f"{team}.*", f"{team}.{bundle_id}"} & set(groups):
        found.append("it doesn't allow the app's keychain")
    return found


def entitlements(source, bundle_id, team, container):
    """What the app is signed with: the project's entitlements as an Xcode export writes them."""
    values = {
        "AppIdentifierPrefix": f"{team}.",
        "PRODUCT_BUNDLE_IDENTIFIER": bundle_id,
        "BY_CLOUDKIT_CONTAINER": container,
    }

    def expand(value):
        if isinstance(value, str):
            value = re.sub(r"\$\((\w+)\)", lambda match: values.get(match[1], match[0]), value)
            if "$(" in value:
                sys.exit(f"The entitlements use a setting this script doesn't know: {value}")
            return value
        if isinstance(value, list):
            return [expand(item) for item in value]
        if isinstance(value, dict):
            return {key: expand(item) for key, item in value.items()}
        return value

    signed = expand(source)
    # The rights a release must not lose: without them the app still runs, signed out and unsynced.
    needed = ("keychain-access-groups", "com.apple.developer.icloud-services",
              "com.apple.developer.icloud-container-identifiers", "com.apple.developer.aps-environment")
    missing = [key for key in needed if key not in signed]
    if missing:
        sys.exit(f"The project's entitlements lack {', '.join(missing)}: is BY_ICLOUD = YES?")
    signed["com.apple.application-identifier"] = f"{team}.{bundle_id}"
    signed["com.apple.developer.team-identifier"] = team
    signed["com.apple.developer.icloud-container-environment"] = "Production"
    signed["com.apple.developer.aps-environment"] = "production"
    return signed


def candidates(paths):
    for path in map(pathlib.Path, paths):
        yield from sorted(path.glob("*.provisionprofile")) if path.is_dir() else [path]


def prepare(options):
    fitting, refused = [], []
    for path in candidates(options.profiles):
        data = path.read_bytes() if path.exists() else b""
        profile = read(data)
        if profile is None:
            refused.append(f"{path}: not a provisioning profile")
            continue
        reasons = problems(profile, options.bundle_id, options.team, options.container)
        if not reasons:
            fitting.append((profile["CreationDate"], data, profile))
        elif len(options.profiles) == 1 or profile.get("ProvisionsAllDevices"):
            refused.append(f"{profile.get('Name', path)}: {'; '.join(reasons)}")
    if not fitting:
        sys.exit("\n  ".join(["No Developer ID profile to sign the Mac release with (DEVELOPMENT.md → Mac updates).",
                              *refused]))
    _, data, profile = max(fitting, key=lambda item: item[0])
    with open(options.entitlements, "rb") as handle:
        signed = entitlements(plistlib.load(handle), options.bundle_id, options.team, options.container)
    output = pathlib.Path(options.output)
    (output / "embedded.provisionprofile").write_bytes(data)
    (output / "entitlements.plist").write_bytes(plistlib.dumps(signed))
    print(f"Profile: {profile['Name']}, until {profile['ExpirationDate']:%Y-%m-%d}")


def check_certificate(options):
    profile = read(pathlib.Path(options.profile).read_bytes()) or {}
    if pathlib.Path(options.certificate).read_bytes() not in profile.get("DeveloperCertificates", []):
        sys.exit("The certificate the app is signed with isn't in its profile: macOS would refuse to launch it.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True)
    command = commands.add_parser("prepare")
    for name in ("bundle-id", "team", "container", "entitlements", "output"):
        command.add_argument(f"--{name}", required=True)
    command.add_argument("profiles", nargs="+")
    command.set_defaults(run=prepare)
    command = commands.add_parser("check-certificate")
    command.add_argument("profile")
    command.add_argument("certificate")
    command.set_defaults(run=check_certificate)
    options = parser.parse_args()
    options.run(options)


if __name__ == "__main__":
    main()
