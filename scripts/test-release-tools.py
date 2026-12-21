#!/usr/bin/env python3
"""Tests for the release tools that run outside Xcode: the version worked out from tags, the App
Store Connect token, the appcast entry, the entitlements read from a signed binary and the profile
the Mac app is signed with.

    python3 scripts/test-release-tools.py
"""

import base64
import datetime
import importlib.util
import json
import pathlib
import plistlib
import shutil
import struct
import subprocess
import tempfile
import unittest

SCRIPTS = pathlib.Path(__file__).resolve().parent
ROOT = SCRIPTS.parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


asc = load("asc", "asc.py")
entry = load("altstore_entry", "altstore-entry.py")
mac_profile = load("mac_profile", "mac-profile.py")


def run(*command, cwd=None, check=True):
    return subprocess.run(command, cwd=cwd, check=check, capture_output=True, text=True)


class NextVersion(unittest.TestCase):
    def repository(self, tags):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        (folder / "scripts").mkdir()
        shutil.copy(SCRIPTS / "next-version.sh", folder / "scripts")
        run("git", "init", "-q", cwd=folder)
        run("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x", cwd=folder)
        for tag in tags:
            run("git", "tag", tag, cwd=folder)
        return folder

    def version(self, folder, *arguments):
        return run("bash", "scripts/next-version.sh", *arguments, cwd=folder).stdout.strip()

    def test_bumps_the_highest_version_tag(self):
        folder = self.repository(["v1.5", "v1.10", "v1.9.2", "vnext", "v2.0-beta"])
        self.assertEqual(self.version(folder, "--current"), "1.10")
        self.assertEqual(self.version(folder), "1.11")
        self.assertEqual(self.version(folder, "minor"), "1.11")
        self.assertEqual(self.version(folder, "patch"), "1.10.1")
        self.assertEqual(self.version(folder, "major"), "2.0")

    def test_patch_releases(self):
        folder = self.repository(["v1.6", "v1.6.1"])
        self.assertEqual(self.version(folder, "patch"), "1.6.2")
        self.assertEqual(self.version(folder, "minor"), "1.7")

    def test_no_tags(self):
        self.assertEqual(self.version(self.repository([]), "minor"), "0.1")

    def test_refuses_anything_else(self):
        result = run("bash", "scripts/next-version.sh", "1.7", cwd=self.repository([]), check=False)
        self.assertEqual(result.returncode, 2)


class AppStoreConnectToken(unittest.TestCase):
    def test_token_verifies_with_the_public_key(self):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        key, public = folder / "key.p8", folder / "public.pem"
        run("openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", str(key))
        run("openssl", "pkey", "-in", str(key), "-pubout", "-out", str(public))

        token = asc.token("ABC123", "issuer", key, now=1000)
        header, payload, signature = token.split(".")
        decode = lambda part: base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))
        self.assertEqual(json.loads(decode(header)), {"alg": "ES256", "kid": "ABC123", "typ": "JWT"})
        self.assertEqual(json.loads(decode(payload)),
                         {"iss": "issuer", "iat": 1000, "exp": 1900, "aud": "appstoreconnect-v1"})

        raw = decode(signature)
        self.assertEqual(len(raw), 64)

        def integer(value):
            data = value.to_bytes(33, "big").lstrip(b"\0")
            data = b"\0" + data if data[0] & 0x80 else data
            return b"\x02" + bytes([len(data)]) + data

        body = integer(int.from_bytes(raw[:32], "big")) + integer(int.from_bytes(raw[32:], "big"))
        (folder / "signature").write_bytes(b"\x30" + bytes([len(body)]) + body)
        (folder / "message").write_text(f"{header}.{payload}")
        result = run("openssl", "dgst", "-sha256", "-verify", str(public), "-signature",
                     str(folder / "signature"), str(folder / "message"), check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_der_with_short_integers(self):
        der = bytes([0x30, 6, 0x02, 1, 5, 0x02, 1, 7])
        self.assertEqual(asc.der_to_raw(der), (5).to_bytes(32, "big") + (7).to_bytes(32, "big"))


class Appcast(unittest.TestCase):
    item = {"version": "1.6", "build": "58", "minimumSystemVersion": "26.0",
            "edSignature": "c2lnbmF0dXJl", "length": 1234}

    def run_appcast(self, tag="v1.6"):
        return run("python3", str(SCRIPTS / "appcast.py"), "--item", str(self.item_path),
                   "--tag", tag, "--appcast", str(self.feed), check=False)

    def setUp(self):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        self.feed = folder / "appcast.xml"
        shutil.copy(ROOT / "docs" / "appcast.xml", self.feed)
        self.item_path = folder / "item.json"
        self.item_path.write_text(json.dumps(self.item))

    def test_adds_one_entry_once(self):
        self.assertEqual(self.run_appcast().returncode, 0)
        first = self.feed.read_text()
        self.assertEqual(self.run_appcast().returncode, 0)
        self.assertEqual(self.feed.read_text(), first)
        self.assertEqual(first.count("<item>"), 1)
        self.assertIn("releases/download/v1.6/Better.YouTube-macOS.zip", first)
        self.assertIn("<sparkle:version>58</sparkle:version>", first)

    def test_refuses_another_version(self):
        self.assertNotEqual(self.run_appcast("v1.7").returncode, 0)


def macho(entitlements=None, signed=True):
    """A minimal 64-bit Mach-O image, signed with those entitlements or none."""
    if not signed:
        return struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0)
    blobs = []
    if entitlements is not None:
        xml = plistlib.dumps(entitlements)
        blobs.append((5, struct.pack(">II", 0xFADE7171, 8 + len(xml)) + xml))
    blobs.append((0, struct.pack(">II", 0xFADE0C02, 8)))  # a stand-in code directory
    offset = 12 + 8 * len(blobs)
    index, data = b"", b""
    for kind, blob in blobs:
        index += struct.pack(">II", kind, offset + len(data))
        data += blob
    superblob = struct.pack(">III", 0xFADE0CC0, offset + len(data), len(blobs)) + index + data
    header_size, command_size = 32, 16
    start = header_size + command_size
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, command_size, 0, 0)
    command = struct.pack("<IIII", 0x1D, command_size, start, len(superblob))
    return header + command + superblob


class Entitlements(unittest.TestCase):
    def test_reads_the_signature(self):
        wanted = {"aps-environment": "production", "com.apple.developer.icloud-services": ["CloudKit"]}
        self.assertEqual(entry.signature_entitlements(macho(wanted)), wanted)

    def test_signed_without_entitlements(self):
        self.assertEqual(entry.signature_entitlements(macho(None)), {})

    def test_unsigned(self):
        self.assertIsNone(entry.signature_entitlements(macho(signed=False)))

    def test_universal_binary(self):
        thin = macho({"get-task-allow": False})
        fat = struct.pack(">II", 0xCAFEBABE, 1) + struct.pack(">IIIII", 0x0100000C, 0, 4096, len(thin), 12)
        image = fat + b"\0" * (4096 - len(fat)) + thin
        self.assertEqual([entry.signature_entitlements(part) for part in entry.slices(image)],
                         [{"get-task-allow": False}])

    def test_bundle(self):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        bundle = folder / "Better.app"
        bundle.mkdir()
        (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Better"}))
        (bundle / "Better").write_bytes(macho({"keychain-access-groups": ["T.a"]}))
        self.assertEqual(entry.entitlements(bundle), {"keychain-access-groups": ["T.a"]})


class MacProfile(unittest.TestCase):
    APP = ("com.example.App", "TEAM", "iCloud.example.App")

    def profile(self, **granted):
        rights = {
            "com.apple.application-identifier": "TEAM.com.example.App",
            "com.apple.developer.icloud-container-identifiers": ["iCloud.example.App"],
            "com.apple.developer.icloud-services": "*",
            "com.apple.developer.icloud-container-environment": "Production",
            "com.apple.developer.aps-environment": "production",
            "keychain-access-groups": ["TEAM.*"],
        }
        rights.update(granted)
        now = datetime.datetime.now()
        return {"Name": "Test", "Platform": ["OSX"], "ProvisionsAllDevices": True, "Entitlements": rights,
                "CreationDate": now, "ExpirationDate": now + datetime.timedelta(days=30),
                "DeveloperCertificates": [b"certificate"]}

    def test_a_fitting_profile(self):
        self.assertEqual(mac_profile.problems(self.profile(), *self.APP), [])

    def test_each_missing_right_is_refused(self):
        for right, value in {
            "com.apple.application-identifier": "TEAM.other",
            "com.apple.developer.icloud-container-identifiers": ["iCloud.com.example.App"],
            "com.apple.developer.icloud-services": [],
            "com.apple.developer.icloud-container-environment": ["Development"],
            "com.apple.developer.aps-environment": "development",
            "keychain-access-groups": [],
        }.items():
            with self.subTest(right):
                self.assertEqual(len(mac_profile.problems(self.profile(**{right: value}), *self.APP)), 1)

    def test_expired_or_not_developer_id(self):
        old = self.profile()
        old["ExpirationDate"] = datetime.datetime(2020, 1, 1)
        self.assertEqual(len(mac_profile.problems(old, *self.APP)), 1)
        development = self.profile()
        del development["ProvisionsAllDevices"]
        self.assertEqual(len(mac_profile.problems(development, *self.APP)), 1)

    def test_reads_the_signed_envelope(self):
        data = b"\x30\x80envelope" + plistlib.dumps(self.profile()) + b"signature"
        self.assertEqual(mac_profile.read(data)["Name"], "Test")
        self.assertIsNone(mac_profile.read(b"nothing"))

    def test_the_project_entitlements_are_filled_in_for_production(self):
        with open(ROOT / "BetterYouTube/BetterYouTube/BetterYouTube-macOS.entitlements", "rb") as handle:
            signed = mac_profile.entitlements(plistlib.load(handle), *self.APP)
        self.assertEqual(signed["keychain-access-groups"], ["TEAM.com.example.App"])
        self.assertEqual(signed["com.apple.developer.icloud-container-identifiers"], ["iCloud.example.App"])
        self.assertEqual(signed["com.apple.developer.icloud-container-environment"], "Production")
        self.assertEqual(signed["com.apple.developer.aps-environment"], "production")
        self.assertNotIn("$(", repr(signed))

    def test_entitlements_without_icloud_are_refused(self):
        with open(ROOT / "BetterYouTube/BetterYouTube/BetterYouTube-macOS-PersonalTeam.entitlements", "rb") as handle:
            with self.assertRaises(SystemExit):
                mac_profile.entitlements(plistlib.load(handle), *self.APP)


if __name__ == "__main__":
    unittest.main(verbosity=1)
