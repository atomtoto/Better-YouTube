#!/usr/bin/env python3
"""Checks docs/altstore-source.json against the AltStore source format.

AltStore compares what a source lists with what it downloads: an app whose entitlements or
usage descriptions differ from its listing is refused, and a version that cannot be parsed is
never offered. The file is written by scripts/release-altstore.sh, so it is checked here too —
on every push, and before anything is committed.

    scripts/check-altstore-source.py                # structure, for every push
    scripts/check-altstore-source.py --publishable  # also what a live source needs
"""

import argparse
import datetime
import json
import pathlib
import re
import sys
from urllib.parse import urlparse

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = ROOT / "docs" / "altstore-source.json"
SIGNING = ROOT / "BetterYouTube" / "Config" / "Signing.xcconfig"

CATEGORIES = {
    "developer", "entertainment", "games", "lifestyle",
    "other", "photo-video", "social", "utilities",
}


class Problems(list):
    def add(self, where, message):
        self.append(f"{where}: {message}")


def setting(name):
    """The value of a build setting in Signing.xcconfig, which the source has to agree with."""
    text = SIGNING.read_text(encoding="utf-8")
    match = re.search(rf"^{name}\s*=\s*(\S+)\s*$", text, re.MULTILINE)
    return match.group(1) if match else None


def is_url(value):
    if not isinstance(value, str):
        return False
    parsed = urlparse(value)
    return parsed.scheme == "https" and bool(parsed.netloc)


def is_date(value):
    if not isinstance(value, str):
        return False
    try:
        datetime.date.fromisoformat(value)
        return True
    except ValueError:
        pass
    try:
        datetime.datetime.fromisoformat(value)
        return True
    except ValueError:
        return False


def check_screenshot(problems, where, shot, ipad=False):
    if isinstance(shot, dict):
        if not is_url(shot.get("imageURL")):
            problems.add(where, "imageURL must be an https URL")
        for key in ("width", "height"):
            if ipad or key in shot:
                value = shot.get(key)
                if not isinstance(value, int) or value <= 0:
                    problems.add(where, f"{key} must be a positive integer" + (" (iPad screenshots need one)" if ipad else ""))
    elif is_url(shot):
        if ipad:
            problems.add(where, "iPad screenshots must be an object with width and height")
    else:
        problems.add(where, "must be an https URL or an object with imageURL")


def check_version(problems, where, entry):
    for key in ("version", "buildVersion", "date", "downloadURL", "size"):
        if key not in entry:
            problems.add(where, f"missing {key}")
    if not is_date(entry.get("date")):
        problems.add(where, "date must be ISO 8601")
    if not is_url(entry.get("downloadURL")):
        problems.add(where, "downloadURL must be an https URL")
    size = entry.get("size")
    if not isinstance(size, int) or size <= 0:
        problems.add(where, "size must be a positive integer")
    if "minOSVersion" in entry and not isinstance(entry["minOSVersion"], str):
        problems.add(where, "minOSVersion must be a string")
    assets = entry.get("assetURLs", {})
    if not isinstance(assets, dict):
        problems.add(where, "assetURLs must be an object")
    else:
        for name, url in assets.items():
            if not is_url(url):
                problems.add(where, f"assetURLs.{name} must be an https URL")


def check_app(problems, where, app, publishable):
    for key in ("name", "bundleIdentifier", "developerName", "localizedDescription",
                "iconURL", "versions", "appPermissions"):
        if key not in app:
            problems.add(where, f"missing {key}")
    for key in ("name", "bundleIdentifier", "developerName", "localizedDescription", "iconURL"):
        if not app.get(key):
            problems.add(where, f"{key} must not be empty")
    if publishable and not re.fullmatch(r"[0-9]{6,}", str(app.get("marketplaceID", ""))):
        problems.add(where, "marketplaceID must be the app's Apple ID (numeric, from App Store Connect)")
    if app.get("category") and app["category"] not in CATEGORIES:
        problems.add(where, f"category must be one of {', '.join(sorted(CATEGORIES))}")
    if not is_url(app.get("iconURL")):
        problems.add(where, "iconURL must be an https URL")

    screens = app.get("screenshots", [])
    if isinstance(screens, dict):
        for key in screens:
            if key not in ("iphone", "ipad"):
                problems.add(where, f"screenshots.{key} is not a device AltStore knows")
        for key, ipad in (("iphone", False), ("ipad", True)):
            for index, shot in enumerate(screens.get(key, [])):
                check_screenshot(problems, f"{where}.screenshots.{key}[{index}]", shot, ipad)
    elif isinstance(screens, list):
        for index, shot in enumerate(screens):
            check_screenshot(problems, f"{where}.screenshots[{index}]", shot)
    else:
        problems.add(where, "screenshots must be an object or an array")
    if publishable and not screens:
        problems.add(where, "a published app needs at least one screenshot")

    versions = app.get("versions")
    if not isinstance(versions, list):
        problems.add(where, "versions must be an array")
        versions = []
    if publishable and not versions:
        problems.add(where, "a published app needs at least one version")
    seen = set()
    for index, entry in enumerate(versions):
        check_version(problems, f"{where}.versions[{index}]", entry)
        pair = (entry.get("version"), entry.get("buildVersion"))
        if pair in seen:
            problems.add(where, f"versions[{index}] repeats {pair[0]} ({pair[1]}), which users would never see")
        seen.add(pair)

    permissions = app.get("appPermissions")
    if isinstance(permissions, dict):
        for key in ("entitlements", "privacy"):
            if key not in permissions:
                problems.add(where, f"appPermissions is missing {key}")
        if not isinstance(permissions.get("entitlements"), list):
            problems.add(where, "appPermissions.entitlements must be an array")
        if not isinstance(permissions.get("privacy"), dict):
            problems.add(where, "appPermissions.privacy must be an object")
    elif permissions is not None:
        problems.add(where, "appPermissions must be an object")


def main():
    parser = argparse.ArgumentParser(description="Checks the AltStore source published with the site.")
    parser.add_argument("--source", default=str(SOURCE), help="the source JSON (default: docs/altstore-source.json)")
    parser.add_argument("--publishable", action="store_true",
                        help="also require what a live source needs: Apple ID, a version, a screenshot")
    arguments = parser.parse_args()

    path = pathlib.Path(arguments.source)
    try:
        source = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        print(f"{path}: {error}", file=sys.stderr)
        return 1

    problems = Problems()
    for key in ("name", "apps"):
        if not source.get(key):
            problems.add("source", f"missing {key}")
    if not isinstance(source.get("apps"), list):
        problems.add("source", "apps must be an array")
    if "news" in source and not isinstance(source["news"], list):
        problems.add("source", "news must be an array")
    if "nsfw" in source and not isinstance(source["nsfw"], bool):
        problems.add("source", "nsfw must be true or false")
    if source.get("tintColor") and not re.fullmatch(r"#?[0-9A-Fa-f]{6}", str(source["tintColor"])):
        problems.add("source", "tintColor must be a hexadecimal colour")

    apps = source.get("apps") or []
    for index, app in enumerate(apps if isinstance(apps, list) else []):
        where = f"apps[{index}]"
        check_app(problems, where, app, arguments.publishable)
        # The iPhone build ships under the App Store record's identifier, which Signing.xcconfig
        # names once: a source that disagrees installs nothing.
        device = setting("BY_DEVICE_BUNDLE_ID")
        if device and app.get("bundleIdentifier") != device:
            problems.add(where, f"bundleIdentifier must be {device} (BY_DEVICE_BUNDLE_ID), not {app.get('bundleIdentifier')}")

    if problems:
        for problem in problems:
            print(f"{path.name}: {problem}", file=sys.stderr)
        return 1
    print(f"{path.name}: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
