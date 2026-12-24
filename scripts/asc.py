#!/usr/bin/env python3
"""App Store Connect, Xcode Cloud included, for the TestFlight, Release and AltStore workflows.

    scripts/asc.py check [--release]
        fails, saying what to fix, unless the key works, one Xcode Cloud workflow starts on ci/
        tags and archives the iPhone app for TestFlight and App Store, and TestFlight has an
        internal group; with --release, also unless the iOS version is free to take a new build
    scripts/asc.py cloud-build --tag ci/v1.6/123-1 --version 1.6
        waits for the Xcode Cloud build that tag started; writes run_id and build (the build
        number) to $GITHUB_OUTPUT
    scripts/asc.py cloud-files --run-id <id> --directory DIR
        downloads that build's Ad Hoc IPA as DIR/Better.YouTube.ipa
    scripts/asc.py testflight --version 1.6 --build 58 [--what-to-test FILE] [--notarization]
        waits for App Store Connect to process the build, writes What to Test and hands it to the
        internal testers; with --notarization, also makes it the build of the iOS version to
        submit for notarization (nothing is submitted)
    scripts/asc.py adp [--version 1.6]
        the newest iOS version Apple accepted for alternative distribution, as JSON:
        {version, state, created, adpId}, or null

GitHub starts every Xcode Cloud build by pushing a temporary tag ci/v<version>/<run>, which
BetterYouTube/ci_scripts/ci_post_clone.sh reads the version from. Credentials are an App Store Connect API key:
BY_ASC_KEY_ID, BY_ASC_ISSUER, and the .p8 itself in BY_ASC_KEY_P8 or at BY_ASC_KEY_PATH. The app
is the one docs/altstore-source.json lists (its marketplaceID is the app's Apple ID);
BY_ASC_APP_ID overrides it. Builds go to every internal TestFlight group, or to those
BY_TESTFLIGHT_GROUPS names, comma-separated.
"""

import argparse
import base64
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
API = "https://api.appstoreconnect.apple.com"
SOURCE = ROOT / "docs" / "altstore-source.json"
IPA_NAME = "Better.YouTube.ipa"
# The tags GitHub pushes to start an Xcode Cloud build look like this one.
CLOUD_TAG_SAMPLE = "ci/v1.0/1-1"
WHAT_TO_TEST_LIMIT = 4000
# Builds App Store Connect refused while processing them.
BUILD_REJECTED = ("FAILED", "INVALID")
# Versions that still take another build and another number.
EDITABLE_STATES = frozenset({
    "DEVELOPER_REJECTED",
    "INVALID_BINARY",
    "METADATA_REJECTED",
    "PREPARE_FOR_SUBMISSION",
    "READY_FOR_REVIEW",
    "REJECTED",
})
# Versions Apple holds: nothing changes until it answers.
REVIEW_STATES = frozenset({
    "IN_REVIEW",
    "PENDING_CONTRACT",
    "WAITING_FOR_EXPORT_COMPLIANCE",
    "WAITING_FOR_REVIEW",
})


class ApiError(Exception):
    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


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
        raise ApiError(f"openssl could not sign with the App Store Connect key: {result.stderr.decode().strip()}")
    return signing_input.decode() + "." + b64url(der_to_raw(result.stdout))


def summarise(detail):
    """The errors App Store Connect gave, in one line."""
    try:
        errors = json.loads(detail).get("errors") or []
    except (ValueError, AttributeError):
        return detail.strip()[:500]
    return " ".join(f"{error.get('title', '')}: {error.get('detail', '')}".strip(": ") for error in errors)


class Client:
    def __init__(self):
        self.key_id = os.environ.get("BY_ASC_KEY_ID", "")
        self.issuer = os.environ.get("BY_ASC_ISSUER", "")
        key_path = os.environ.get("BY_ASC_KEY_PATH", "")
        text = os.environ.get("BY_ASC_KEY_P8", "")
        if not (self.key_id and self.issuer and (key_path or text)):
            raise ApiError("Set BY_ASC_KEY_ID, BY_ASC_ISSUER and BY_ASC_KEY_P8 (or BY_ASC_KEY_PATH): an App Store "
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
        """The decoded answer; None for a GET of something that doesn't exist."""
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
                raise ApiError(f"App Store Connect answered {error.code} to {method} {path}: {summarise(detail)}",
                               error.code)
            except urllib.error.URLError as error:
                if attempt < 4:
                    time.sleep(5 * (attempt + 1))
                    continue
                raise ApiError(f"Could not reach App Store Connect: {error.reason}")
        raise ApiError("App Store Connect kept failing.")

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
        raise ApiError(f"No marketplaceID in {SOURCE.name}: set BY_ASC_APP_ID to the app's Apple ID.")
    return value


# --- Small helpers ----------------------------------------------------------------------------

def attributes(item):
    return (item or {}).get("attributes") or {}


def related_id(item, name):
    return ((((item or {}).get("relationships") or {}).get(name) or {}).get("data") or {}).get("id")


def lower(state):
    return (state or "unknown").lower().replace("_", " ")


def github_output(key, value):
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(f"{key}={value}\n")


def summary(lines):
    print("\n".join(lines))
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n\n")


def version_state(version):
    found = attributes(version)
    return found.get("appVersionState") or found.get("appStoreState") or ""


def trim_what_to_test(text):
    """What to Test as TestFlight takes it: at most 4000 characters, cut at a line."""
    text = (text or "").strip()
    if len(text) <= WHAT_TO_TEST_LIMIT:
        return text
    cut = text[:WHAT_TO_TEST_LIMIT - 2]
    if "\n" in cut:
        cut = cut[:cut.rindex("\n")]
    return cut.rstrip() + "\n…"


def ios_versions(client):
    return client.get_all(f"/v1/apps/{app_id()}/appStoreVersions", {"filter[platform]": "IOS", "limit": 200})


# --- TestFlight groups ------------------------------------------------------------------------

def internal_groups(client):
    """The internal TestFlight groups builds go to: those BY_TESTFLIGHT_GROUPS names, else all."""
    groups = [group for group in client.get_all("/v1/betaGroups", {"filter[app]": app_id(), "limit": 200})
              if attributes(group).get("isInternalGroup")]
    names = [name.strip() for name in os.environ.get("BY_TESTFLIGHT_GROUPS", "").split(",") if name.strip()]
    available = ", ".join(sorted(attributes(group).get("name", "?") for group in groups)) or "none"
    if not groups:
        raise ApiError("The app has no internal TestFlight group: create one in App Store Connect → TestFlight "
                       "and add yourself to it.")
    if not names:
        return groups
    by_name = {attributes(group).get("name"): group for group in groups}
    missing = [name for name in names if name not in by_name]
    if missing:
        raise ApiError(f"No internal TestFlight group is named {', '.join(missing)} (BY_TESTFLIGHT_GROUPS); "
                       f"the internal groups are: {available}.")
    return [by_name[name] for name in names]


# --- Xcode Cloud ------------------------------------------------------------------------------

def xcode_cloud_product(client):
    product = client.get(f"/v1/apps/{app_id()}/ciProduct")
    if not product or not product.get("data"):
        raise ApiError("Xcode Cloud is not set up for this app: in Xcode, open the Report navigator, choose "
                       "Cloud and create the workflow DEVELOPMENT.md → Releases describes.")
    return product["data"]


def starts_on_tag(workflow, tag):
    """Whether pushing this tag starts the workflow."""
    source = (attributes(workflow).get("tagStartCondition") or {}).get("source") or {}
    if source.get("isAllMatch"):
        return True
    for item in source.get("patterns") or []:
        pattern = item.get("pattern") or ""
        if tag.startswith(pattern) if item.get("isPrefix") else tag == pattern:
            return True
    return False


def is_ios_archive(action):
    return action.get("actionType") == "ARCHIVE" and (
        action.get("platform") == "IOS" or action.get("destination") == "ANY_IOS_DEVICE")


def cloud_workflow_problems(client):
    """(problems, notes) about the Xcode Cloud workflow GitHub starts."""
    product = xcode_cloud_product(client)
    workflows = [
        workflow for workflow in client.get_all(f"/v1/ciProducts/{product['id']}/workflows", {"limit": 200})
        if attributes(workflow).get("isEnabled", True) and starts_on_tag(workflow, CLOUD_TAG_SAMPLE)
    ]
    if not workflows:
        return ["No enabled Xcode Cloud workflow starts on tags beginning with ci/: give one a Tag Changes "
                "start condition for custom tags beginning with ci/ (DEVELOPMENT.md → Releases)."], []
    if len(workflows) > 1:
        names = ", ".join(attributes(workflow).get("name", "?") for workflow in workflows)
        return [f"Several Xcode Cloud workflows start on ci/ tags ({names}): keep one, or every build runs "
                "twice."], []
    found = attributes(workflows[0])
    name = found.get("name", "?")
    print(f"Xcode Cloud workflow: {name}.")
    problems, notes = [], []
    archives = [action for action in found.get("actions") or [] if is_ios_archive(action)]
    if not archives:
        problems.append(f"The Xcode Cloud workflow {name} has no Archive - iOS action.")
    elif not any(action.get("buildDistributionAudience") == "APP_STORE_ELIGIBLE" for action in archives):
        problems.append(f"The Archive - iOS action of the Xcode Cloud workflow {name} must prepare the build "
                        "for TestFlight and App Store: notarization needs that build.")
    if found.get("branchStartCondition") or found.get("pullRequestStartCondition") or found.get("scheduledStartCondition"):
        notes.append(f"The Xcode Cloud workflow {name} also starts on branches, pull requests or a schedule: "
                     "those builds spend the included compute hours too.")
    note = build_number_note(client, product["id"])
    if note:
        notes.append(note)
    return problems, notes


def build_number_note(client, product_id):
    """A warning when Xcode Cloud's next build number is one App Store Connect already passed."""
    numbers = [str(attributes(build).get("version", "")) for build in
               client.get_all("/v1/builds", {"filter[app]": app_id(), "fields[builds]": "version", "limit": 200})]
    highest = max((int(number) for number in numbers if number.isdigit()), default=0)
    if not highest:
        return None
    runs = (client.get(f"/v1/ciProducts/{product_id}/buildRuns",
                       {"sort": "-number", "limit": 1, "fields[ciBuildRuns]": "number"}) or {}).get("data") or []
    upcoming = int(attributes(runs[0]).get("number") or 0) + 1 if runs else 1
    if upcoming <= highest:
        return (f"Xcode Cloud would number its next build {upcoming}, but App Store Connect already has build "
                f"{highest}: in App Store Connect → Xcode Cloud → Settings → Build Number, make the next one at "
                f"least {highest + 1}.")
    return None


def reference_name(payload, run):
    """The tag (or branch) an Xcode Cloud build was made from."""
    included = {item["id"]: attributes(item) for item in payload.get("included") or []
                if item.get("type") == "scmGitReferences"}
    reference = included.get(related_id(run, "sourceBranchOrTag")) or {}
    canonical = reference.get("canonicalName") or ""
    return canonical[len("refs/tags/"):] if canonical.startswith("refs/tags/") else reference.get("name", "")


def find_cloud_run(client, product_id, tag, timeout):
    """The Xcode Cloud build the tag started, once Xcode Cloud lists it."""
    deadline = time.time() + timeout
    while True:
        payload = client.get(f"/v1/ciProducts/{product_id}/buildRuns",
                             {"sort": "-number", "limit": 20, "include": "sourceBranchOrTag"}) or {}
        for run in payload.get("data") or []:
            if reference_name(payload, run) == tag:
                return run
        if time.time() >= deadline:
            raise ApiError(f"Xcode Cloud started no build for {tag} within {timeout // 60} minutes: check that "
                           "its workflow is enabled and starts on Tag Changes for tags beginning with ci/.")
        time.sleep(15)


def wait_for_cloud_run(client, run_id, timeout):
    deadline = time.time() + timeout
    reported = None
    while True:
        run = client.get(f"/v1/ciBuildRuns/{run_id}")["data"]
        progress = attributes(run).get("executionProgress", "PENDING")
        if progress == "COMPLETE":
            return run
        if progress != reported:
            print(f"Xcode Cloud build {attributes(run).get('number', '?')}: {lower(progress)}.", flush=True)
            reported = progress
        if time.time() >= deadline:
            raise ApiError(f"Xcode Cloud build {attributes(run).get('number', '?')} was still {lower(progress)} "
                           f"after {timeout // 60} minutes.")
        time.sleep(60)


def uploaded_build(client, run_id, timeout=600):
    """(build number, version) of the iOS build an Xcode Cloud build uploaded, or None."""
    deadline = time.time() + timeout
    while True:
        # The run's list only serves to name its builds: asked there to include their version too,
        # App Store Connect hands them back stripped of every attribute. /v1/builds tells the rest.
        listed = (client.get(f"/v1/ciBuildRuns/{run_id}/builds", {"limit": 50}) or {}).get("data") or []
        payload = {}
        if listed:
            payload = client.get("/v1/builds", {"filter[id]": ",".join(build["id"] for build in listed),
                                                "include": "preReleaseVersion", "limit": 50}) or {}
        trains = {item["id"]: attributes(item) for item in payload.get("included") or []
                  if item.get("type") == "preReleaseVersions"}
        for build in payload.get("data") or []:
            train = trains.get(related_id(build, "preReleaseVersion")) or {}
            if train.get("platform") == "IOS":
                return str(attributes(build).get("version", "")), train.get("version", "")
        if time.time() >= deadline:
            return None
        time.sleep(30)


def is_ad_hoc(file_name):
    """Whether an export is the Ad Hoc one, which Xcode 15 renamed Release Testing."""
    letters = re.sub(r"[^a-z]", "", file_name.lower())
    return "adhoc" in letters or "releasetesting" in letters


def ad_hoc_exports(client, run_id):
    found = []
    for action in client.get_all(f"/v1/ciBuildRuns/{run_id}/actions", {"limit": 200}):
        if attributes(action).get("actionType") != "ARCHIVE":
            continue
        for artifact in client.get_all(f"/v1/ciBuildActions/{action['id']}/artifacts", {"limit": 200}):
            details = attributes(artifact)
            if details.get("fileType") == "ARCHIVE_EXPORT" and is_ad_hoc(details.get("fileName", "")):
                found.append(artifact)
    return found


def download(url, path):
    for attempt in range(4):
        try:
            with urllib.request.urlopen(urllib.request.Request(url), timeout=300) as response, \
                    open(path, "wb") as handle:
                shutil.copyfileobj(response, handle, 1024 * 1024)
            return
        except (urllib.error.URLError, OSError) as error:
            if attempt == 3:
                raise ApiError(f"Could not download {os.path.basename(path)}: {error}")
            time.sleep(10 * (attempt + 1))


def extract_ipa(path, destination):
    """Write the IPA, which is the file itself or sits in the export folder Xcode Cloud zipped;
    False when there is none."""
    if not zipfile.is_zipfile(path):
        return False
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        if any(name.startswith("Payload/") for name in names):
            shutil.copyfile(path, destination)
            return True
        ipas = [name for name in names if name.endswith(".ipa")]
        if not ipas:
            return False
        with archive.open(ipas[0]) as source, open(destination, "wb") as target:
            shutil.copyfileobj(source, target)
    return True


# --- App Store Connect builds -----------------------------------------------------------------

def find_build(client, version, number):
    """The iOS build of this version and number, or None."""
    payload = client.get("/v1/builds", {
        "filter[app]": app_id(),
        "filter[version]": str(number),
        "filter[preReleaseVersion.platform]": "IOS",
        "include": "preReleaseVersion",
        "limit": 50,
    }) or {}
    trains = {item["id"]: attributes(item) for item in payload.get("included") or []}
    for build in payload.get("data") or []:
        if (trains.get(related_id(build, "preReleaseVersion")) or {}).get("version", version) == version:
            return build
    return None


def wait_for_build(client, version, number, timeout):
    deadline = time.time() + timeout
    reported = None
    while True:
        build = find_build(client, version, number)
        state = attributes(build).get("processingState") if build else "NOT_LISTED_YET"
        if state == "VALID":
            return build
        if state in BUILD_REJECTED:
            raise ApiError(f"App Store Connect rejected build {version} ({number}): {lower(state)}.")
        if state != reported:
            print(f"Build {version} ({number}): {lower(state)}.", flush=True)
            reported = state
        if time.time() >= deadline:
            raise ApiError(f"Build {version} ({number}) was still {lower(state)} after {timeout // 60} minutes; "
                           "re-run this job to wait again.")
        time.sleep(30)


def set_what_to_test(client, build_id, text):
    locales = sorted({
        attributes(item).get("locale")
        for item in client.get_all("/v1/betaAppLocalizations", {"filter[app]": app_id(), "limit": 200})
        if attributes(item).get("locale")
    }) or ["en-US"]
    existing = {attributes(item).get("locale"): item["id"]
                for item in client.get_all(f"/v1/builds/{build_id}/betaBuildLocalizations", {"limit": 200})}
    for locale in locales:
        if locale in existing:
            client.request("PATCH", f"/v1/betaBuildLocalizations/{existing[locale]}", body={"data": {
                "type": "betaBuildLocalizations", "id": existing[locale], "attributes": {"whatsNew": text}}})
        else:
            client.request("POST", "/v1/betaBuildLocalizations", body={"data": {
                "type": "betaBuildLocalizations",
                "attributes": {"locale": locale, "whatsNew": text},
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}},
            }})
    return locales


def add_to_groups(client, build_id, groups):
    lines = []
    for group in groups:
        name = attributes(group).get("name", "?")
        if attributes(group).get("hasAccessToAllBuilds"):
            lines.append(f"{name}: gets every build by itself")
            continue
        try:
            client.request("POST", f"/v1/builds/{build_id}/relationships/betaGroups",
                           body={"data": [{"type": "betaGroups", "id": group["id"]}]})
        except ApiError as error:
            if error.status != 409:
                raise
        lines.append(f"{name}: added")
    return lines


def prepare_notarization(client, version, build_id):
    """Give the iOS version to submit for notarization this number and this build, creating it if
    need be; nothing is submitted."""
    versions = ios_versions(client)
    editable = [item for item in versions if version_state(item) in EDITABLE_STATES]
    held = [item for item in versions if version_state(item) in REVIEW_STATES]
    if editable:
        target = editable[0]
        previous = attributes(target).get("versionString")
        if previous != version:
            client.request("PATCH", f"/v1/appStoreVersions/{target['id']}", body={"data": {
                "type": "appStoreVersions", "id": target["id"], "attributes": {"versionString": version}}})
            outcome = f"version {previous} renamed {version}"
        else:
            outcome = f"version {version} reused"
    elif held:
        raise ApiError(f"iOS {attributes(held[0]).get('versionString')} is with Apple "
                       f"({lower(version_state(held[0]))}): once Apple answers, or once you remove it from "
                       "review in App Store Connect, re-run this job.")
    else:
        target = client.request("POST", "/v1/appStoreVersions", body={"data": {
            "type": "appStoreVersions",
            "attributes": {"platform": "IOS", "versionString": version, "reviewType": "NOTARIZATION"},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id()}}},
        }})["data"]
        outcome = f"version {version} created"
    client.request("PATCH", f"/v1/appStoreVersions/{target['id']}/relationships/build",
                   body={"data": {"type": "builds", "id": build_id}})
    return outcome


# --- Commands ---------------------------------------------------------------------------------

def command_check(client, arguments):
    app = client.get(f"/v1/apps/{app_id()}")
    if not app:
        raise ApiError(f"App Store Connect has no app {app_id()} for this key (BY_ASC_APP_ID, or the "
                       f"marketplaceID in {SOURCE.name}).")
    print(f"App Store Connect: {attributes(app['data']).get('name', '?')} "
          f"({attributes(app['data']).get('bundleId', '?')}).")
    problems, notes = cloud_workflow_problems(client)
    try:
        groups = internal_groups(client)
        print("Internal testers: " + ", ".join(attributes(group).get("name", "?") for group in groups) + ".")
    except ApiError as error:
        problems.append(str(error))
    if arguments.release:
        for version in ios_versions(client):
            if version_state(version) in REVIEW_STATES:
                problems.append(f"iOS {attributes(version).get('versionString', '?')} is with Apple "
                                f"({lower(version_state(version))}): wait for its answer, or remove it from "
                                "review in App Store Connect.")
    for note in notes:
        print(f"::warning::{note}")
    if problems:
        raise ApiError(" ".join(problems))


def command_cloud_build(client, arguments):
    product = xcode_cloud_product(client)
    run = find_cloud_run(client, product["id"], arguments.tag, arguments.start_timeout)
    number = attributes(run).get("number", "?")
    print(f"Xcode Cloud build {number} builds {arguments.tag}.", flush=True)
    github_output("run_id", run["id"])
    run = wait_for_cloud_run(client, run["id"], arguments.timeout)
    status = attributes(run).get("completionStatus") or "UNKNOWN"
    archives = [action for action in client.get_all(f"/v1/ciBuildRuns/{run['id']}/actions", {"limit": 200})
                if attributes(action).get("actionType") == "ARCHIVE"]
    failed = [f"{attributes(action).get('name', 'Archive')} ({lower(attributes(action).get('completionStatus'))})"
              for action in archives if attributes(action).get("completionStatus") != "SUCCEEDED"]
    if failed or not archives:
        raise ApiError(f"Xcode Cloud build {number} ended {lower(status)}: {', '.join(failed) or 'no archive'}. "
                       "Its logs are in App Store Connect → Xcode Cloud → Builds; re-run this job to start "
                       "another build.")
    if status != "SUCCEEDED":
        print(f"::warning::Xcode Cloud build {number} ended {lower(status)} after archiving: a post-action "
              "failed; see App Store Connect → Xcode Cloud → Builds.")
    found = uploaded_build(client, run["id"])
    if not found:
        raise ApiError(f"Xcode Cloud build {number} uploaded no iOS build to App Store Connect: the Archive - iOS "
                       "action must prepare it for TestFlight and App Store.")
    build, version = found
    if version != arguments.version:
        raise ApiError(f"Xcode Cloud built {version}, not {arguments.version}: is BetterYouTube/ci_scripts/ci_post_clone.sh "
                       "in this commit?")
    github_output("build", build)
    summary([f"### Xcode Cloud build {number}", "", f"- iOS {version} ({build}) uploaded to App Store Connect"])


def command_cloud_files(client, arguments):
    deadline = time.time() + arguments.timeout
    while True:
        exports = ad_hoc_exports(client, arguments.run_id)
        if exports or time.time() >= deadline:
            break
        print("Waiting for Xcode Cloud to list the Ad Hoc export.", flush=True)
        time.sleep(60)
    if not exports:
        raise ApiError("Xcode Cloud made no Ad Hoc export: it makes one only when the developer account has a "
                       "registered device (developer.apple.com → Devices).")
    os.makedirs(arguments.directory, exist_ok=True)
    destination = os.path.join(arguments.directory, IPA_NAME)
    work = tempfile.mkdtemp()
    try:
        for index, artifact in enumerate(exports):
            url = attributes(artifact).get("downloadUrl") or attributes(
                (client.get(f"/v1/ciArtifacts/{artifact['id']}") or {}).get("data")).get("downloadUrl")
            if not url:
                continue
            raw = os.path.join(work, f"export-{index}")
            download(url, raw)
            if extract_ipa(raw, destination):
                print(f"Downloaded {destination} ({os.path.getsize(destination) // 1024} KiB).")
                return
    finally:
        shutil.rmtree(work, ignore_errors=True)
    raise ApiError("None of Xcode Cloud's Ad Hoc exports holds an IPA.")


def command_testflight(client, arguments):
    build = wait_for_build(client, arguments.version, arguments.build, arguments.timeout)
    lines = [f"### iOS {arguments.version} ({arguments.build})"]
    text = ""
    if arguments.what_to_test:
        with open(arguments.what_to_test, encoding="utf-8") as handle:
            text = trim_what_to_test(handle.read())
    if text:
        lines.append(f"- What to Test: written in {', '.join(set_what_to_test(client, build['id'], text))}")
    for line in add_to_groups(client, build["id"], internal_groups(client)):
        lines.append(f"- TestFlight group {line}")
    if arguments.notarization:
        outcome = prepare_notarization(client, arguments.version, build["id"])
        lines.append(f"- Notarization: {outcome}, with this build. In App Store Connect, check its What's New "
                     "and submit it; AltStore PAL lists it once Apple accepts it.")
    summary(lines)


def command_adp(client, arguments):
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
        package = related_id(version, "alternativeDistributionPackage")
        if not package:
            # Not every answer carries the linkage: ask for it.
            linked = client.get(f"/v1/appStoreVersions/{version['id']}/alternativeDistributionPackage")
            package = ((linked or {}).get("data") or {}).get("id")
        if package:
            found.append({
                "version": attributes(version).get("versionString"),
                "state": attributes(version).get("appVersionState"),
                "created": attributes(version).get("createdDate") or "",
                "adpId": package,
            })
    print(json.dumps(max(found, key=lambda item: item["created"]) if found else None))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    check = commands.add_parser("check", help="Check what a run needs from App Store Connect.")
    check.add_argument("--release", action="store_true", help="The run prepares a version for notarization.")
    check.set_defaults(run=command_check)

    cloud = commands.add_parser("cloud-build", help="Wait for the Xcode Cloud build a ci/ tag started.")
    cloud.add_argument("--tag", required=True, help="The tag that started it, such as ci/v1.6/123-1.")
    cloud.add_argument("--version", required=True, help="The version the tag names; the build must carry it.")
    cloud.add_argument("--start-timeout", type=int, default=900)
    cloud.add_argument("--timeout", type=int, default=7200)
    cloud.set_defaults(run=command_cloud_build)

    files = commands.add_parser("cloud-files", help="Download an Xcode Cloud build's Ad Hoc IPA.")
    files.add_argument("--run-id", required=True, help="The Xcode Cloud build's id, as cloud-build wrote it.")
    files.add_argument("--directory", required=True)
    files.add_argument("--timeout", type=int, default=900)
    files.set_defaults(run=command_cloud_files)

    testflight = commands.add_parser("testflight", help="Hand a build to the internal testers.")
    testflight.add_argument("--version", required=True)
    testflight.add_argument("--build", required=True)
    testflight.add_argument("--what-to-test", help="A file holding What to Test.")
    testflight.add_argument("--notarization", action="store_true",
                            help="Also make it the build of the iOS version to submit for notarization.")
    testflight.add_argument("--timeout", type=int, default=3600)
    testflight.set_defaults(run=command_testflight)

    package = commands.add_parser("adp", help="The newest version accepted for alternative distribution.")
    package.add_argument("--version", default="")
    package.set_defaults(run=command_adp)

    arguments = parser.parse_args()
    try:
        arguments.run(Client(), arguments)
    except ApiError as error:
        if os.environ.get("GITHUB_ACTIONS"):
            print(f"::error::{error}")
        print(f"asc.py: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
