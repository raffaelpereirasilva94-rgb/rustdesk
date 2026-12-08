"""Download the exact approved technician artifact from CircleCI job 129."""
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import sys
import urllib.parse
import urllib.request
import zipfile

API = "https://circleci.com/api/v2/project/circleci/WHmNLasUeC6Qr1kjX3jNs3/4c34a7ca-50e6-47bb-ad6d-6cb6cbbd1f26/129/artifacts"
NAME = "MRDesk-v0.2.0-technician-windows-x64-candidate-unsigned.zip"
SHA256 = "577f8448d6d26fa8fcf8ea2d8c7bf43fc47e0f4a91820fdd3749caa640deebee"

def trusted(url):
    u = urllib.parse.urlsplit(url)
    h = u.hostname or ""
    return (u.scheme == "https" and not u.username and not u.password
            and (h == "circleci.com" or h.endswith(".circleci.com")
                 or h == "circle-artifacts.com" or h.endswith(".circle-artifacts.com"))
            and u.port in (None, 443))

class SafeRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        u = urllib.parse.urlsplit(newurl)
        if u.scheme != "https" or u.username or u.password:
            raise RuntimeError("Unsafe redirect")
        result = super().redirect_request(req, fp, code, msg, headers, newurl)
        if result is not None and not trusted(newurl):
            result.remove_header("Circle-token")
            result.remove_header("Authorization")
        return result

def main():
    token = os.environ.pop("MRDESK_ARTIFACT_TOKEN", "")
    if not token:
        print("MRDESK_ARTIFACT_TOKEN missing", file=sys.stderr)
        return 1
    dest = Path(sys.argv[1]).resolve()
    dest.mkdir(parents=True, exist_ok=False)
    opener = urllib.request.build_opener(SafeRedirect())
    headers = {"Circle-Token": token, "Accept": "application/json"}
    items = []
    page = None
    for _ in range(10):
        endpoint = API + ("?" + urllib.parse.urlencode({"page-token": page}) if page else "")
        with opener.open(urllib.request.Request(endpoint, headers=headers), timeout=45) as response:
            result = json.load(response)
        items.extend(result["items"])
        page = result.get("next_page_token")
        if not page:
            break
    else:
        raise RuntimeError("Unexpected artifact pagination")
    matches = [x for x in items if x["path"].replace("\\", "/").split("/")[-1] == NAME]
    if len(matches) != 1 or not trusted(matches[0]["url"]):
        raise RuntimeError("Approved artifact not uniquely found or URL untrusted")
    archive = dest / NAME
    digest = hashlib.sha256()
    total = 0
    with opener.open(urllib.request.Request(matches[0]["url"], headers={"Circle-Token": token}), timeout=90) as response, archive.open("xb") as out:
        while True:
            chunk = response.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > 100 * 1024 * 1024:
                raise RuntimeError("Artifact exceeds size limit")
            digest.update(chunk)
            out.write(chunk)
    if digest.hexdigest() != SHA256:
        raise RuntimeError("Approved ZIP integrity mismatch")
    print("PIPELINE_39_ZIP_SHA256_OK")
    app = dest / "app"
    app.mkdir()
    with zipfile.ZipFile(archive) as z:
        for item in z.infolist():
            name = item.filename
            path = PurePosixPath(name)
            if ("\\" in name or ":" in name or path.is_absolute()
                    or ".." in path.parts or not path.parts
                    or stat.S_ISLNK(item.external_attr >> 16)):
                raise RuntimeError("Unsafe archive entry")
        z.extractall(app)
    print("APP_EXTRACTED_FROM_APPROVED_ARTIFACT")
    return 0

if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        # HTTP exception messages may contain signed URLs.
        print("Artifact retrieval failed: " + type(exc).__name__, file=sys.stderr)
        sys.exit(1)
