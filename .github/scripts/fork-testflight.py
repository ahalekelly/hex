# /// script
# requires-python = ">=3.11"
# dependencies = ["PyJWT[crypto]>=2.10,<3"]
# ///
"""Distribute an uploaded Hex Cloud build to Public TestFlight."""

import json
import os
import sys
import time
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

import jwt

API = "https://api.appstoreconnect.apple.com/v1"
KEY_ID = "ZT4M83BNFY"
ISSUER = "1572e43c-4c24-4268-b52e-3f9460b87529"


def api(path, *, query=None, method="GET", data=None):
    now = int(time.time())
    token = jwt.encode(
        {"iss": ISSUER, "aud": "appstoreconnect-v1", "iat": now, "exp": now + 300},
        os.environ["ASC_KEY_P8"], algorithm="ES256", headers={"kid": KEY_ID},
    )
    url = f"{API}/{path}"
    if query:
        url += "?" + urlencode(query)
    request = Request(
        url,
        data=json.dumps({"data": data}).encode() if data is not None else None,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        method=method,
    )
    try:
        with urlopen(request, timeout=30) as response:
            return json.load(response) if response.status != 204 else None
    except HTTPError as error:
        errors = json.load(error)["errors"]
        reason = "; ".join(f"{item['code']}: {item['title']}" for item in errors)
        raise SystemExit(f"App Store Connect {method} {path}: HTTP {error.code}: {reason}") from None


def hex_app_and_public_group():
    app, = api("apps", query={"filter[bundleId]": "akelly.hex.mobile"})["data"]
    group, = api("betaGroups", query={
        "filter[app]": app["id"], "filter[name]": "Public", "filter[isInternalGroup]": "false",
    })["data"]
    return app["id"], group["id"]


def read_build(app, number):
    return api("builds", query={
        "filter[app]": app, "filter[version]": number, "filter[expired]": "false",
        "include": "betaGroups,buildBetaDetail,betaAppReviewSubmission",
        "fields[builds]": "processingState,usesNonExemptEncryption,betaGroups,buildBetaDetail,betaAppReviewSubmission",
        "fields[betaGroups]": "name",
    })


def distribute(number):
    app, group = hex_app_and_public_group()
    deadline = time.monotonic() + 75 * 60
    print(f"Waiting for TestFlight build {number} to finish processing", flush=True)
    while time.monotonic() < deadline:
        response = read_build(app, number)
        if response["data"]:
            build, = response["data"]
            state = build["attributes"]["processingState"]
            if state == "VALID":
                break
            if state != "PROCESSING":
                raise SystemExit(f"Build {number} failed processing: {state}")
        time.sleep(30)
    else:
        raise SystemExit(f"Timed out waiting for TestFlight build {number}")

    detail, = (item for item in response["included"] if item["type"] == "buildBetaDetails")
    external_state = detail["attributes"]["externalBuildState"]
    if build["attributes"]["usesNonExemptEncryption"] is not False:
        raise SystemExit(f"Build {number} needs an export compliance decision ({external_state})")

    if not detail["attributes"]["autoNotifyEnabled"]:
        api(f"buildBetaDetails/{detail['id']}", method="PATCH", data={
            "type": "buildBetaDetails", "id": detail["id"], "attributes": {"autoNotifyEnabled": True},
        })
    if not any(item["type"] == "betaGroups" and item["id"] == group for item in response["included"]):
        api(f"betaGroups/{group}/relationships/builds", method="POST",
            data=[{"type": "builds", "id": build["id"]}])
    print(f"Build {number} is assigned to Public")

    submission = next((item for item in response["included"] if item["type"] == "betaAppReviewSubmissions"), None)
    if submission is None:
        submission = api("betaAppReviewSubmissions", method="POST", data={
            "type": "betaAppReviewSubmissions",
            "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}},
        })["data"]
    review_state = submission["attributes"]["betaReviewState"]
    if review_state == "REJECTED":
        raise SystemExit(f"Beta App Review rejected build {number}")
    print(f"Build {number} Beta App Review: {review_state}")


if __name__ == "__main__":
    distribute(sys.argv[1])
