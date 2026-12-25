#!/usr/bin/env python3
"""Tests for the release tools that run outside Xcode: the version worked out from tags, the App
Store Connect token and calls (against a fake server), the version Xcode Cloud stamps, the appcast
entry, the entitlements read from a signed binary and the profile the Mac app is signed with.

    python3 scripts/test-release-tools.py
"""

import argparse
import base64
import contextlib
import datetime
import http.server
import importlib.util
import io
import json
import os
import pathlib
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.parse
import zipfile
from unittest import mock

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


class FakeAppStoreConnect:
    """A local server answering the App Store Connect calls asc.py makes, from canned answers, and
    noting every request."""

    def __init__(self, test):
        self.answers = {}
        self.requests = []
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *arguments):
                pass

            def answer(self):
                path, _, query = self.path.partition("?")
                length = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(length)) if length else None
                fake.requests.append((self.command, path, urllib.parse.parse_qs(query), body))
                found = fake.answers.get((self.command, path))
                if found is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                status, payload = found if isinstance(found, tuple) else (200, found)
                data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = do_PATCH = do_DELETE = answer

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        test.addCleanup(self.server.server_close)
        test.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

        folder = pathlib.Path(tempfile.mkdtemp())
        test.addCleanup(shutil.rmtree, folder)
        key = folder / "key.p8"
        run("openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", str(key))
        self.output = folder / "github-output"
        environment = {"BY_ASC_KEY_ID": "KEY", "BY_ASC_ISSUER": "issuer", "BY_ASC_KEY_PATH": str(key),
                       "BY_ASC_APP_ID": "123", "GITHUB_OUTPUT": str(self.output), "BY_TESTFLIGHT_GROUPS": "",
                       "no_proxy": "127.0.0.1", "NO_PROXY": "127.0.0.1"}
        patch = mock.patch.dict(os.environ, environment)
        patch.start()
        test.addCleanup(patch.stop)
        for name, value in (("API", self.url), ("time", mock.Mock(time=time.time, sleep=lambda _: None))):
            patch = mock.patch.object(asc, name, value)
            patch.start()
            test.addCleanup(patch.stop)

    def sent(self, method, path):
        return [body for verb, where, _, body in self.requests if (verb, where) == (method, path)]


def ios_build(identifier="b58", number="58", version="1.6", state="VALID"):
    return {
        "data": [{"type": "builds", "id": identifier,
                  "attributes": {"version": number, "processingState": state},
                  "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "p1"}}}}],
        "included": [{"type": "preReleaseVersions", "id": "p1", "attributes": {"platform": "IOS", "version": version}}],
    }


class AppStoreConnectCommands(unittest.TestCase):
    def setUp(self):
        self.fake = FakeAppStoreConnect(self)
        self.fake.answers[("GET", "/v1/apps/123/ciProduct")] = {"data": {"type": "ciProducts", "id": "product"}}

    def call(self, function, **arguments):
        with contextlib.redirect_stdout(io.StringIO()):
            function(asc.Client(), argparse.Namespace(**arguments))

    def outputs(self):
        lines = self.fake.output.read_text().splitlines() if self.fake.output.exists() else []
        return dict(line.split("=", 1) for line in lines)

    def workflow(self, audience="APP_STORE_ELIGIBLE", pattern="ci/"):
        return {"data": [{"type": "ciWorkflows", "id": "w1", "attributes": {
            "name": "GitHub", "isEnabled": True,
            "tagStartCondition": {"source": {"isAllMatch": False, "patterns": [{"pattern": pattern, "isPrefix": True}]}},
            "actions": [{"actionType": "ARCHIVE", "platform": "IOS", "buildDistributionAudience": audience}],
        }}]}

    def checked(self, workflow):
        answers = self.fake.answers
        answers[("GET", "/v1/apps/123")] = {"data": {"id": "123", "attributes": {"name": "Better YouTube"}}}
        answers[("GET", "/v1/ciProducts/product/workflows")] = workflow
        answers[("GET", "/v1/builds")] = {"data": [{"type": "builds", "id": "b", "attributes": {"version": "57"}}]}
        answers[("GET", "/v1/ciProducts/product/buildRuns")] = {"data": [{"id": "r", "attributes": {"number": 57}}]}
        answers[("GET", "/v1/betaGroups")] = {"data": [
            {"type": "betaGroups", "id": "g1", "attributes": {"name": "Me", "isInternalGroup": True}}]}
        self.call(asc.command_check, release=False)

    def test_check_passes_with_the_workflow_github_starts(self):
        self.checked(self.workflow())

    def test_check_wants_the_build_prepared_for_the_app_store(self):
        with self.assertRaisesRegex(asc.ApiError, "TestFlight and App Store"):
            self.checked(self.workflow(audience="INTERNAL_ONLY"))

    def test_check_wants_a_workflow_on_ci_tags(self):
        with self.assertRaisesRegex(asc.ApiError, "beginning with ci/"):
            self.checked(self.workflow(pattern="v"))

    def cloud_build(self, version="1.6"):
        answers = self.fake.answers
        answers[("GET", "/v1/ciProducts/product/buildRuns")] = {
            "data": [
                {"type": "ciBuildRuns", "id": "r2", "attributes": {"number": 59},
                 "relationships": {"sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": "t2"}}}},
                {"type": "ciBuildRuns", "id": "r1", "attributes": {"number": 58},
                 "relationships": {"sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": "t1"}}}},
            ],
            "included": [
                {"type": "scmGitReferences", "id": "t2", "attributes": {"name": "ci/v1.6/2-1", "canonicalName": "refs/tags/ci/v1.6/2-1"}},
                {"type": "scmGitReferences", "id": "t1", "attributes": {"name": "ci/v1.6/1-1", "canonicalName": "refs/tags/ci/v1.6/1-1"}},
            ],
        }
        answers[("GET", "/v1/ciBuildRuns/r1")] = {"data": {"type": "ciBuildRuns", "id": "r1", "attributes": {
            "number": 58, "executionProgress": "COMPLETE", "completionStatus": "SUCCEEDED"}}}
        answers[("GET", "/v1/ciBuildRuns/r1/actions")] = {"data": [{"type": "ciBuildActions", "id": "a1", "attributes": {
            "name": "Archive - iOS", "actionType": "ARCHIVE", "completionStatus": "SUCCEEDED"}}]}
        answers[("GET", "/v1/ciBuildRuns/r1/builds")] = {"data": [{"type": "builds", "id": "b58"}]}
        answers[("GET", "/v1/builds")] = ios_build(version=version)
        self.call(asc.command_cloud_build, tag="ci/v1.6/1-1", version="1.6", start_timeout=60, timeout=60)

    def test_cloud_build_follows_the_build_of_its_tag(self):
        self.cloud_build()
        self.assertEqual(self.outputs(), {"run_id": "r1", "build": "58"})
        asked = {path: query for _, path, query, _ in self.fake.requests}
        # With an include, the run's list comes back without the builds' attributes.
        self.assertNotIn("include", asked["/v1/ciBuildRuns/r1/builds"])
        self.assertEqual(asked["/v1/builds"]["filter[id]"], ["b58"])

    def test_cloud_build_refuses_another_version(self):
        with self.assertRaisesRegex(asc.ApiError, "ci_post_clone"):
            self.cloud_build(version="1.0")

    def test_cloud_files_downloads_the_ad_hoc_ipa(self):
        ipa = io.BytesIO()
        with zipfile.ZipFile(ipa, "w") as archive:
            archive.writestr("Payload/BetterYouTube.app/Info.plist", "plist")
        export = io.BytesIO()
        with zipfile.ZipFile(export, "w") as archive:
            archive.writestr("BetterYouTube Ad Hoc/BetterYouTube.ipa", ipa.getvalue())
            archive.writestr("BetterYouTube Ad Hoc/DistributionSummary.plist", "summary")
        answers = self.fake.answers
        answers[("GET", "/v1/ciBuildRuns/r1/actions")] = {"data": [{"id": "a1", "attributes": {"actionType": "ARCHIVE"}}]}
        answers[("GET", "/v1/ciBuildActions/a1/artifacts")] = {"data": [
            {"id": "x1", "attributes": {"fileType": "ARCHIVE_EXPORT", "fileName": "BetterYouTube App Store.zip",
                                        "downloadUrl": f"{self.fake.url}/files/store.zip"}},
            {"id": "x2", "attributes": {"fileType": "ARCHIVE_EXPORT", "fileName": "BetterYouTube Ad Hoc.zip",
                                        "downloadUrl": f"{self.fake.url}/files/adhoc.zip"}},
        ]}
        answers[("GET", "/files/adhoc.zip")] = export.getvalue()
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        self.call(asc.command_cloud_files, run_id="r1", directory=str(folder), timeout=0)
        self.assertEqual((folder / "Better.YouTube.ipa").read_bytes(), ipa.getvalue())
        self.assertFalse(any(path == "/files/store.zip" for _, path, _, _ in self.fake.requests))

    def hand_out(self, versions):
        answers = self.fake.answers
        answers[("GET", "/v1/builds")] = ios_build()
        answers[("GET", "/v1/betaGroups")] = {"data": [
            {"type": "betaGroups", "id": "g1", "attributes": {"name": "Me", "isInternalGroup": True}},
            {"type": "betaGroups", "id": "g2", "attributes": {"name": "Everyone", "isInternalGroup": False}},
        ]}
        answers[("POST", "/v1/betaBuildLocalizations")] = (201, {"data": {"id": "l1"}})
        answers[("POST", "/v1/builds/b58/relationships/betaGroups")] = (204, b"")
        answers[("GET", "/v1/apps/123/appStoreVersions")] = {"data": versions}
        answers[("POST", "/v1/appStoreVersions")] = (201, {"data": {"type": "appStoreVersions", "id": "new"}})
        answers[("PATCH", "/v1/appStoreVersions/old")] = {"data": {"id": "old"}}
        for identifier in ("new", "old"):
            answers[("PATCH", f"/v1/appStoreVersions/{identifier}/relationships/build")] = (204, b"")
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        (folder / "what-to-test.txt").write_text("- Something new\n")
        self.call(asc.command_testflight, version="1.6", build="58", what_to_test=str(folder / "what-to-test.txt"),
                  notarization=True, timeout=60)

    def test_testflight_hands_the_build_out_and_creates_the_notarization_version(self):
        self.hand_out([])
        self.assertEqual(self.fake.sent("POST", "/v1/betaBuildLocalizations")[0]["data"]["attributes"],
                         {"locale": "en-US", "whatsNew": "- Something new"})
        self.assertEqual(self.fake.sent("POST", "/v1/builds/b58/relationships/betaGroups"),
                         [{"data": [{"type": "betaGroups", "id": "g1"}]}])
        created = self.fake.sent("POST", "/v1/appStoreVersions")[0]["data"]["attributes"]
        self.assertEqual(created, {"platform": "IOS", "versionString": "1.6", "reviewType": "NOTARIZATION"})
        self.assertEqual(self.fake.sent("PATCH", "/v1/appStoreVersions/new/relationships/build"),
                         [{"data": {"type": "builds", "id": "b58"}}])

    def test_testflight_renames_a_version_never_submitted(self):
        self.hand_out([{"type": "appStoreVersions", "id": "old",
                          "attributes": {"versionString": "1.5", "appVersionState": "PREPARE_FOR_SUBMISSION"}}])
        self.assertEqual(self.fake.sent("POST", "/v1/appStoreVersions"), [])
        self.assertEqual(self.fake.sent("PATCH", "/v1/appStoreVersions/old")[0]["data"]["attributes"],
                         {"versionString": "1.6"})
        self.assertEqual(self.fake.sent("PATCH", "/v1/appStoreVersions/old/relationships/build"),
                         [{"data": {"type": "builds", "id": "b58"}}])

    def test_testflight_waits_while_apple_holds_a_version(self):
        with self.assertRaisesRegex(asc.ApiError, "with Apple"):
            self.hand_out([{"type": "appStoreVersions", "id": "old",
                              "attributes": {"versionString": "1.5", "appVersionState": "WAITING_FOR_REVIEW"}}])


class XcodeCloudPostClone(unittest.TestCase):
    def stamp(self, tag):
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        project = folder / "BetterYouTube" / "BetterYouTube.xcodeproj" / "project.pbxproj"
        project.parent.mkdir(parents=True)
        shutil.copy(ROOT / "BetterYouTube" / "BetterYouTube.xcodeproj" / "project.pbxproj", project)
        environment = dict(os.environ, CI_PRIMARY_REPOSITORY_PATH=str(folder), CI_TAG=tag, CI_BUILD_NUMBER="61")
        result = subprocess.run(["sh", str(ROOT / "BetterYouTube" / "ci_scripts" / "ci_post_clone.sh")], env=environment,
                                capture_output=True, text=True)
        return result, project.read_text()

    def test_takes_the_version_from_the_ci_tag(self):
        result, project = self.stamp("ci/v1.6/987-2")
        self.assertEqual(result.returncode, 0, result.stderr)
        versions = set(re.findall(r"MARKETING_VERSION = ([^;]+);", project))
        builds = set(re.findall(r"CURRENT_PROJECT_VERSION = ([^;]+);", project))
        self.assertEqual((versions, builds), ({"1.6"}, {"61"}))

    def test_refuses_a_tag_without_a_version(self):
        result, _ = self.stamp("ci/vnext/987-2")
        self.assertEqual(result.returncode, 1)


class XcodeCloudScripts(unittest.TestCase):
    def test_sit_next_to_the_project_and_find_the_repository(self):
        # Xcode Cloud silently skips a ci_scripts/ anywhere else, and runs the scripts from inside it.
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        app = folder / "BetterYouTube"
        project = app / "BetterYouTube.xcodeproj" / "project.pbxproj"
        project.parent.mkdir(parents=True)
        shutil.copy(ROOT / "BetterYouTube" / "BetterYouTube.xcodeproj" / "project.pbxproj", project)
        shutil.copytree(ROOT / "BetterYouTube" / "ci_scripts", app / "ci_scripts")
        shutil.copytree(SCRIPTS, folder / "scripts")
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith(("CI_", "BY_")) and key not in ("SRCROOT", "DEVELOPMENT_TEAM")}
        environment.update(CI_TAG="ci/v9.8/1-1", CI_BUILD_NUMBER="7", BY_SIGNING_ICLOUD="YES")
        for name in ("ci_post_clone.sh", "ci_pre_xcodebuild.sh", "ci_post_xcodebuild.sh"):
            self.assertTrue(os.access(app / "ci_scripts" / name, os.X_OK), name)
            subprocess.run(["./" + name], cwd=app / "ci_scripts", env=environment, check=True,
                           capture_output=True, text=True)
        self.assertIn("MARKETING_VERSION = 9.8;", project.read_text())
        self.assertIn("BY_ICLOUD = YES", (app / "Config" / "Detected.xcconfig").read_text())


class AltStorePackage(unittest.TestCase):
    def publish(self, records):
        """Runs publish-altstore.sh against an AltStore that answers each GET with the next record."""
        folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        for name in ("scripts/publish-altstore.sh", "docs/altstore-source.json"):
            (folder / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / name, folder / name)
        for index, record in enumerate(records):
            (folder / f"record{index}.json").write_text(json.dumps(record))
        tools = folder / "bin"
        tools.mkdir()
        (tools / "gh").write_text('#!/bin/sh\necho \'{"isDraft": false, "body": ""}\'\n')
        (tools / "curl").write_text(f"""#!/bin/sh
case "$*" in
    *POST*) echo "$*" >> "{folder}/posts" ;;
    *)
        while [ $# -gt 0 ]; do [ "$1" = -o ] && into="$2"; shift; done
        count=$(cat "{folder}/gets" 2> /dev/null || echo 0)
        [ -f "{folder}/record$count.json" ] || count=$((count - 1))
        cp "{folder}/record$count.json" "$into"
        echo $((count + 1)) > "{folder}/gets"
        printf 200
        ;;
esac
""")
        for tool in tools.iterdir():
            tool.chmod(0o755)
        environment = dict(os.environ, PATH=f"{tools}{os.pathsep}{os.environ['PATH']}", BY_ADP_POLL_SECONDS="0")
        environment.pop("GITHUB_OUTPUT", None)
        result = subprocess.run(["bash", str(folder / "scripts" / "publish-altstore.sh"),
                                 "--version", "9.8", "--adp-id", "abc"], env=environment,
                                capture_output=True, text=True, timeout=60)
        posts = folder / "posts"
        return result, posts.read_text().splitlines() if posts.exists() else []

    def test_asks_again_after_a_failure_and_says_why_it_failed_again(self):
        stale = {"status": "failure", "updated": "1", "note": "Sign the agreement."}
        again = {"status": "failure", "updated": "2", "note": "Sign the new agreement."}
        result, posts = self.publish([stale, stale, again])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Sign the new agreement.", result.stderr)
        self.assertEqual(len(posts), 1)

    def test_waits_for_the_new_attempt_before_calling_it(self):
        stale = {"status": "failure", "updated": "1"}
        result, posts = self.publish([stale, {"status": "processing", "updated": "2"},
                                      {"status": "failure", "updated": "3", "note": "Broken package."}])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("Broken package.", result.stderr)
        self.assertEqual(len(posts), 1)


class Appcast(unittest.TestCase):
    # A version docs/appcast.xml will not list.
    item = {"version": "0.9", "build": "58", "minimumSystemVersion": "26.0",
            "edSignature": "c2lnbmF0dXJl", "length": 1234}

    def run_appcast(self, tag="v0.9"):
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
        published = self.feed.read_text().count("<item>")
        self.assertEqual(self.run_appcast().returncode, 0)
        first = self.feed.read_text()
        self.assertEqual(self.run_appcast().returncode, 0)
        self.assertEqual(self.feed.read_text(), first)
        self.assertEqual(first.count("<item>"), published + 1)
        self.assertIn("releases/download/v0.9/Better.YouTube-macOS.zip", first)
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
