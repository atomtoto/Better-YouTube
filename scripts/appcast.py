#!/usr/bin/env python3
"""Adds a Mac release to docs/appcast.xml, the feed Sparkle reads.

    scripts/appcast.py --item build/mac/appcast-item.json --tag v1.6

The item is what scripts/build-macos.sh wrote: version, build, minimum macOS, and the archive's
EdDSA signature and length. The archive is the release asset Better.YouTube-macOS.zip. Running it
twice for the same release changes nothing, so a re-run of the workflow is safe.
"""

import argparse
import datetime
import json
import pathlib
import sys
import xml.etree.ElementTree as ElementTree
from email.utils import format_datetime
from xml.sax.saxutils import escape, quoteattr

ROOT = pathlib.Path(__file__).resolve().parent.parent
REPOSITORY = "atomtoto/Better-YouTube"
ASSET = "Better.YouTube-macOS.zip"
MARKER = "\t\t<!-- The next release goes directly below this line. -->\n"


def entry(item, tag, published):
    url = f"https://github.com/{REPOSITORY}/releases/download/{tag}/{ASSET}"
    notes = f"https://github.com/{REPOSITORY}/releases/tag/{tag}"
    return url, (
        "\t\t<item>\n"
        f"\t\t\t<title>Version {escape(item['version'])}</title>\n"
        f"\t\t\t<pubDate>{format_datetime(published)}</pubDate>\n"
        f"\t\t\t<sparkle:version>{escape(str(item['build']))}</sparkle:version>\n"
        f"\t\t\t<sparkle:shortVersionString>{escape(item['version'])}</sparkle:shortVersionString>\n"
        f"\t\t\t<sparkle:minimumSystemVersion>{escape(item['minimumSystemVersion'])}</sparkle:minimumSystemVersion>\n"
        f"\t\t\t<sparkle:releaseNotesLink>{escape(notes)}</sparkle:releaseNotesLink>\n"
        f"\t\t\t<enclosure url={quoteattr(url)} sparkle:edSignature={quoteattr(item['edSignature'])} "
        f"length=\"{int(item['length'])}\" type=\"application/octet-stream\" />\n"
        "\t\t</item>\n"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--item", required=True, help="appcast-item.json from scripts/build-macos.sh")
    parser.add_argument("--tag", required=True, help="the release tag, e.g. v1.6")
    parser.add_argument("--appcast", default=str(ROOT / "docs" / "appcast.xml"))
    arguments = parser.parse_args()

    item = json.loads(pathlib.Path(arguments.item).read_text(encoding="utf-8"))
    for key in ("version", "build", "minimumSystemVersion", "edSignature", "length"):
        if key not in item:
            sys.exit(f"{arguments.item} has no {key}.")
    if arguments.tag != f"v{item['version']}":
        sys.exit(f"The item is version {item['version']}, not {arguments.tag}.")

    path = pathlib.Path(arguments.appcast)
    feed = path.read_text(encoding="utf-8")
    url, text = entry(item, arguments.tag, datetime.datetime.now(datetime.timezone.utc))
    if url in feed:
        print(f"{arguments.tag} is already in {path.name}.")
        return
    if MARKER not in feed:
        sys.exit(f"{path.name} lost its marker line; restore it and retry.")
    feed = feed.replace(MARKER, MARKER + text, 1)
    ElementTree.fromstring(feed.encode("utf-8"))
    path.write_text(feed, encoding="utf-8")
    print(f"Added {arguments.tag} ({item['build']}) to {path.name}.")


if __name__ == "__main__":
    main()
