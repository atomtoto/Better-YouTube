#!/usr/bin/env python3
"""The few App Store Connect API calls the release workflows make, with nothing to install.

    scripts/asc.py xcode-cloud-check --workflow Release
        fails unless the key works and Xcode Cloud has that workflow
    scripts/asc.py xcode-cloud-start --workflow TestFlight --branch main   (or --tag v1.6)
        starts that Xcode Cloud workflow there; prints the build {id, number, progress, status}
    scripts/asc.py xcode-cloud-find --workflow Release --tag v1.6 --commit <sha> [--wait 1500]
                                    [--start-after 600]
        the newest build of that workflow for that tag, waiting for one to appear, and starting
        one itself if none has after --start-after seconds
    scripts/asc.py xcode-cloud-wait --workflow Release (--tag v1.6 --commit <sha> | --run <id>)
                                    [--timeout 7200]
        waits for that build to finish, and fails unless it succeeded
    scripts/asc.py adp [--version 1.6]
        the newest iOS version Apple accepted for alternative distribution: {version, state, adpId}

Credentials are an App Store Connect API key: BY_ASC_KEY_ID, BY_ASC_ISSUER, and the .p8 itself
in BY_ASC_KEY_P8 or at BY_ASC_KEY_PATH. The app is the one docs/altstore-source.json lists
(its marketplaceID is the app's Apple ID); BY_ASC_APP_ID overrides it. Results go to stdout as
JSON, progress to stderr.
"""

import argparse
import base64
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
API = "https://api.appstoreconnect.apple.com"
SOURCE = ROOT / "docs" / "altstore-source.json"


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def say(message):
    print(message, file=sys.stderr, flush=True)


# --- Authentication ---------------------------------------------------------------------------

def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(signature, size=32):
    """An ECDSA signature as openssl writes it (DER) to the r‖s form JWT uses."""
    def read_length(data, index):
        length = data[index]
        index += 1
        if length & 0x80:
            count = length & 0x7F
            length = int.from_bytes(data[index:index + count], "big")
            index += count
        return length, index

    if signature[0] != 0x30:
        raise ValueError("not a DER sequence")
    _, index = read_length(signature, 1)
    numbers = []
    for _ in range(2):
        if signature[index] != 0x02:
            raise ValueError("not a DER integer")
        length, index = read_length(signature, index + 1)
        numbers.append(int.from_bytes(signature[index:index + length], "big"))
        index += length
    return b"".join(number.to_bytes(size, "big") for number in numbers)


def token(key_id, issuer, key_path, now=None):
    """A JWT for the API, signed ES256 by openssl: the standard library has no elliptic curves."""
    now = int(now if now is not None else time.time())
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {"iss": issuer, "iat": now, "exp": now + 15 * 60, "aud": "appstoreconnect-v1"}
    signing_input = ".".join(
        b64url(json.dumps(part, separators=(",", ":")).encode()) for part in (header, payload)
    ).encode()
    result = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_path)],
        input=signing_input, capture_output=True,
    )
    if result.returncode != 0:
        fail(f"openssl could not sign with the App Store Connect key: {result.stderr.decode().strip()}")
    return signing_input.decode() + "." + b64url(der_to_raw(result.stdout))


class Client:
    def __init__(self):
        self.key_id = os.environ.get("BY_ASC_KEY_ID", "")
        self.issuer = os.environ.get("BY_ASC_ISSUER", "")
        key_path = os.environ.get("BY_ASC_KEY_PATH", "")
        text = os.environ.get("BY_ASC_KEY_P8", "")
        if not (self.key_id and self.issuer and (key_path or text)):
            fail("Set BY_ASC_KEY_ID, BY_ASC_ISSUER and BY_ASC_KEY_P8 (or BY_ASC_KEY_PATH): an App Store "
                 "Connect API key, from Users and Access → Integrations → App Store Connect API.")
        if not key_path:
            handle = tempfile.NamedTemporaryFile("w", suffix=".p8", delete=False)
            os.chmod(handle.name, 0o600)
            handle.write(text.strip() + "\n")
            handle.close()
            key_path = handle.name
        self.key_path = key_path
        self._token = None
        self._token_time = 0

    def authorization(self):
        if not self._token or time.time() - self._token_time > 10 * 60:
            self._token = token(self.key_id, self.issuer, self.key_path)
            self._token_time = time.time()
        return f"Bearer {self._token}"

    def request(self, method, path, query=None, body=None):
        url = path if path.startswith("https://") else API + path
        if query:
            url += "?" + urllib.parse.urlencode(query, safe="[],")
        data = json.dumps(body).encode() if body is not None else None
        for attempt in range(5):
            request = urllib.request.Request(url, data=data, method=method)
            request.add_header("Authorization", self.authorization())
            if data is not None:
                request.add_header("Content-Type", "application/json")
            try:
                with urllib.request.urlopen(request, timeout=60) as response:
                    payload = response.read()
                    return json.loads(payload) if payload else {}
            except urllib.error.HTTPError as error:
                detail = error.read().decode(errors="replace")
                if error.code == 404 and method == "GET":
                    return None
                if error.code in (429, 500, 502, 503, 504) and attempt < 4:
                    time.sleep(5 * (attempt + 1))
                    continue
                fail(f"App Store Connect answered {error.code} to {method} {path}:\n{detail}")
            except urllib.error.URLError as error:
                if attempt < 4:
                    time.sleep(5 * (attempt + 1))
                    continue
                fail(f"Could not reach App Store Connect: {error.reason}")
        fail("App Store Connect kept failing.")

    def get(self, path, query=None):
        return self.request("GET", path, query)

    def get_all(self, path, query=None):
        """Every item of a paged list, following its next links."""
        page = self.get(path, query)
        items = []
        while page:
            items += page.get("data") or []
            following = (page.get("links") or {}).get("next")
            page = self.get(following) if following else None
        return items


def app_id():
    if os.environ.get("BY_ASC_APP_ID"):
        return os.environ["BY_ASC_APP_ID"]
    source = json.loads(SOURCE.read_text(encoding="utf-8"))
    value = str((source.get("apps") or [{}])[0].get("marketplaceID", ""))
    if not value:
        fail(f"No marketplaceID in {SOURCE.name}: set BY_ASC_APP_ID to the app's Apple ID.")
    return value


# --- Xcode Cloud ------------------------------------------------------------------------------

def workflow(client, name):
    product = client.get(f"/v1/apps/{app_id()}/ciProduct")
    if not product or not product.get("data"):
        fail("This app has no Xcode Cloud product: set Xcode Cloud up for it in Xcode first.")
    workflows = client.get_all(f"/v1/ciProducts/{product['data']['id']}/workflows",
                               {"limit": 200, "fields[ciWorkflows]": "name,isEnabled"})
    for candidate in workflows:
        if candidate["attributes"].get("name") == name:
            if candidate["attributes"].get("isEnabled") is False:
                fail(f"The Xcode Cloud workflow '{name}' is disabled.")
            return candidate["id"]
    names = ", ".join(sorted(repr(item["attributes"].get("name")) for item in workflows)) or "none"
    fail(f"No Xcode Cloud workflow named '{name}' (found {names}).")


def describe(run):
    attributes = run["attributes"]
    return {
        "id": run["id"],
        "number": attributes.get("number"),
        "progress": attributes.get("executionProgress"),
        "status": attributes.get("completionStatus"),
    }


def runs_for(client, workflow_id, tag, commit):
    """The workflow's recent builds of that tag or commit, newest first.

    The API filters build runs by nothing useful, so the newest are read and matched here: by the
    tag's name, or by the commit, which Apple puts in sourceCommit or destinationCommit depending
    on the kind of build."""
    page = client.get(f"/v1/ciWorkflows/{workflow_id}/buildRuns", {
        "limit": 50,
        "sort": "-number",
        "include": "sourceBranchOrTag",
        "fields[scmGitReferences]": "name,kind",
    }) or {}
    references = {item["id"]: item.get("attributes", {}) for item in page.get("included") or []}
    matches = []
    for run in page.get("data") or []:
        attributes = run.get("attributes", {})
        shas = {(attributes.get(key) or {}).get("commitSha") or "" for key in ("sourceCommit", "destinationCommit")}
        reference = ((run.get("relationships") or {}).get("sourceBranchOrTag") or {}).get("data") or {}
        name = references.get(reference.get("id"), {}).get("name")
        if (tag and name == tag) or (commit and any(sha and sha.startswith(commit) for sha in shas)):
            matches.append(run)
    return matches


def xcode_cloud_find(client, arguments):
    workflow_id = workflow(client, arguments.workflow)
    started = time.time()
    deadline = started + arguments.wait
    started_here = False
    while True:
        matches = runs_for(client, workflow_id, arguments.tag, arguments.commit)
        # A build gets its number when it is created; one without is looked at again.
        if matches and matches[0]["attributes"].get("number"):
            print(json.dumps(describe(matches[0])))
            return
        # The tag normally starts the build by itself (a Tag Changes start condition); when it
        # hasn't, the build is started here instead, once.
        if (not matches and not started_here and arguments.tag
                and 0 <= arguments.start_after <= time.time() - started):
            say(f"Xcode Cloud hasn't started on {arguments.tag} by itself: starting it.")
            run = start_build(client, workflow_id, "TAG", arguments.tag)
            started_here = True
            if run["number"]:
                print(json.dumps(run))
                return
        if time.time() >= deadline:
            fail(f"Xcode Cloud has no '{arguments.workflow}' build for {arguments.tag or arguments.commit}. "
                 f"Its start condition should be Tag Changes on v* (DEVELOPMENT.md → Releases).")
        say("Waiting for Xcode Cloud to start the build…")
        time.sleep(30)


def xcode_cloud_wait(client, arguments):
    workflow_id = workflow(client, arguments.workflow)
    deadline = time.time() + arguments.timeout
    last = None
    while True:
        if arguments.run:
            found = client.get(f"/v1/ciBuildRuns/{arguments.run}")
            matches = [found["data"]] if found and found.get("data") else []
        else:
            # The newest build, so a Rebuild in Xcode Cloud after a failure is the one followed.
            matches = runs_for(client, workflow_id, arguments.tag, arguments.commit)
        if matches:
            run = describe(matches[0])
            if run["progress"] == "COMPLETE":
                print(json.dumps(run))
                if run["status"] != "SUCCEEDED":
                    fail(f"Xcode Cloud build {run['number']} ended {run['status']}. Its log is in "
                         f"App Store Connect → Xcode Cloud; Rebuild it there, then re-run this job.")
                return
            state = (run["number"], run["progress"])
            if state != last:
                say(f"Xcode Cloud build {run['number']}: {run['progress']}")
                last = state
        if time.time() >= deadline:
            fail("Gave up waiting for Xcode Cloud.")
        time.sleep(60)


def start_build(client, workflow_id, kind, name):
    """Starts the workflow on a branch or a tag Xcode Cloud knows, waiting a little for a new tag."""
    repository = client.get(f"/v1/ciWorkflows/{workflow_id}/repository")
    if not repository or not repository.get("data"):
        fail("The Xcode Cloud workflow has no repository.")
    reference = None
    for _ in range(10):
        references = client.get_all(f"/v1/scmRepositories/{repository['data']['id']}/gitReferences",
                                    {"limit": 200, "fields[scmGitReferences]": "name,canonicalName,isDeleted,kind"})
        reference = next((item for item in references
                          if item["attributes"].get("kind") == kind
                          and item["attributes"].get("name") == name
                          and not item["attributes"].get("isDeleted")), None)
        if reference:
            break
        time.sleep(30)
    if not reference:
        fail(f"Xcode Cloud does not know a {kind.lower()} named {name}.")
    created = client.request("POST", "/v1/ciBuildRuns", body={"data": {
        "type": "ciBuildRuns",
        "attributes": {},
        "relationships": {
            "workflow": {"data": {"type": "ciWorkflows", "id": workflow_id}},
            "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": reference["id"]}},
        },
    }})
    return describe(created["data"])


def xcode_cloud_start(client, arguments):
    workflow_id = workflow(client, arguments.workflow)
    if arguments.tag:
        print(json.dumps(start_build(client, workflow_id, "TAG", arguments.tag)))
    else:
        print(json.dumps(start_build(client, workflow_id, "BRANCH", arguments.branch)))


def xcode_cloud_check(client, arguments):
    workflow(client, arguments.workflow)
    say(f"Xcode Cloud has a '{arguments.workflow}' workflow.")


# --- Alternative distribution -----------------------------------------------------------------

def adp(client, arguments):
    query = {
        "filter[platform]": "IOS",
        "limit": 50,
        "include": "alternativeDistributionPackage",
        "fields[appStoreVersions]": "versionString,appVersionState,createdDate,alternativeDistributionPackage",
    }
    if arguments.version:
        query["filter[versionString]"] = arguments.version
    versions = client.get(f"/v1/apps/{app_id()}/appStoreVersions", query) or {}
    found = []
    for version in versions.get("data") or []:
        package = ((version.get("relationships") or {}).get("alternativeDistributionPackage") or {}).get("data")
        if not package:
            # Not every answer carries the linkage: ask for it.
            linked = client.get(f"/v1/appStoreVersions/{version['id']}/alternativeDistributionPackage")
            package = (linked or {}).get("data")
        if package:
            found.append({
                "version": version["attributes"].get("versionString"),
                "state": version["attributes"].get("appVersionState"),
                "created": version["attributes"].get("createdDate") or "",
                "adpId": package["id"],
            })
    if not found:
        print(json.dumps(None))
        return
    print(json.dumps(max(found, key=lambda item: item["created"])))


def main():
    parser = argparse.ArgumentParser(description="App Store Connect calls for the release workflows.")
    commands = parser.add_subparsers(dest="command", required=True)

    check = commands.add_parser("xcode-cloud-check")
    check.add_argument("--workflow", required=True)

    start = commands.add_parser("xcode-cloud-start")
    start.add_argument("--workflow", required=True)
    start.add_argument("--branch", default="main")
    start.add_argument("--tag", default="")

    find = commands.add_parser("xcode-cloud-find")
    find.add_argument("--wait", type=int, default=1500)
    find.add_argument("--start-after", type=int, default=-1, help="seconds; -1 never starts a build")
    follow = commands.add_parser("xcode-cloud-wait")
    follow.add_argument("--timeout", type=int, default=7200)
    follow.add_argument("--run", default="", help="a build's id, as xcode-cloud-start printed it")
    for command in (find, follow):
        command.add_argument("--workflow", required=True)
        command.add_argument("--tag", default="")
        command.add_argument("--commit", default="")

    package = commands.add_parser("adp")
    package.add_argument("--version", default="")

    arguments = parser.parse_args()
    if arguments.command == "xcode-cloud-find" and not (arguments.tag or arguments.commit):
        parser.error("give --tag, --commit or both")
    if arguments.command == "xcode-cloud-wait" and not (arguments.tag or arguments.commit or arguments.run):
        parser.error("give --run, or --tag and --commit")
    client = Client()
    {
        "xcode-cloud-check": xcode_cloud_check,
        "xcode-cloud-start": xcode_cloud_start,
        "xcode-cloud-find": xcode_cloud_find,
        "xcode-cloud-wait": xcode_cloud_wait,
        "adp": adp,
    }[arguments.command](client, arguments)


if __name__ == "__main__":
    main()
