"""Recover reviewed inputs for the unsigned MRDesk Client UI candidate only."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid

SOURCE = "ac0fbdaed9c17fe0df933b9e6fd5adbf23d8bbfa"
UI = "835b9ce3deb637bc7b2fa7878535c62b914aca45"
WF = "a6edf7f2-047b-4e97-b077-34dfa3fcd832"
JOBS = {
    178: ("windows-native-bootstrap", "ce3f0c3e-21f8-4a0e-85ce-f90664ce15ba"),
    182: ("windows-core-build", "19a1226e-9c6b-4ed9-b529-638be3574dec"),
    184: ("windows-package", "4730fad8-ae79-46e1-91c4-c5fca90c6c49"),
}
DLL = {
    "target/release/librustdesk.dll": (41427968, "17C868F1B0887ADF8E654618A3CC50C37173766B1B3B1DFAE62F8B988EE838A0"),
    "target/release/deps/dylib_virtual_display.dll": (310784, "6062AAD596201EB0CCC0A3CC8F1817FA11CCDCEFDDC2C206DBA3F1D1A690036A"),
}
BRIDGE = {
    "src/bridge_generated.rs": 165654,
    "src/bridge_generated.io.rs": 59686,
    "flutter/lib/generated_bridge.dart": 453125,
    "flutter/lib/generated_bridge.freezed.dart": 23588,
    "flutter/macos/Runner/bridge_generated.h": 63347,
    "flutter/ios/Runner/bridge_generated.h": 63347,
}
META = {"release-profile.txt": "client", "release-features.txt": "hwcodec,vram,flutter"}
REVIEW = {".circleci/config.yml", ".circleci/client_visual.py"}
VISUAL = {"flutter/lib/desktop/pages/desktop_tab_page.dart",
          "flutter/lib/desktop/widgets/mr_client_panel.dart",
          "flutter/windows/runner/flutter_window.cpp", "flutter/windows/runner/flutter_window.h"}


class Stop(Exception):
    pass


def check(ok, reason):
    if not ok:
        raise Stop(reason)


def git(*args):
    return subprocess.check_output(["git", *args]).decode().rstrip("\n")


def verify_tree():
    check(not git("status", "--porcelain"), "Dirty checkout")
    for sha in (SOURCE, UI):
        if subprocess.run(["git", "cat-file", "-e", sha + "^{commit}"]).returncode:
            git("fetch", "--no-tags", "origin", sha)
    check(git("rev-parse", UI + "^") == SOURCE, "UI parent mismatch")
    git("merge-base", "--is-ancestor", UI, "HEAD")
    def changes(a, b):
        return set(git("diff", "--no-renames", "--name-only", a, b, "--").splitlines())
    check(changes(SOURCE, UI) == VISUAL, "Unexpected original changes")
    check(changes(UI, "HEAD") == REVIEW, "Unreviewed changes: use full workflow")
    for path in REVIEW:
        check(git("ls-tree", "HEAD", "--", path).startswith("100644 blob "), "Invalid CI file")


def verify_file(name, data):
    digest = hashlib.sha256(data).hexdigest().upper()
    if name in DLL:
        check((len(data), digest) == DLL[name], "DLL integrity: " + name)
    elif name in META:
        check(data.decode("ascii").strip() == META[name], "Profile/features mismatch")
    else:
        check(name in BRIDGE and len(data) == BRIDGE[name], "Bridge size mismatch")
    return digest


def recover(token, dest):
    # Reuse the existing project's API origin and redirect policy.
    helper = runpy.run_path("res/mrdesk/fetch-client-repack.py")
    project = helper["PROJECT"]
    opener = urllib.request.build_opener(helper["SafeRedirect"]())

    def read(url, maximum):
        check(helper["trusted"](url), "Invalid artifact host")
        request = urllib.request.Request(url)
        request.add_unredirected_header("Circle-Token", token)
        with opener.open(request, timeout=90) as response:
            data = response.read(maximum + 1)
        check(0 < len(data) <= maximum, "Invalid response size")
        return data

    def api(path):
        return json.loads(read(helper["BASE"] + path, 4000000))

    def pages(path):
        suffix = ""
        for _ in range(20):
            page = api(path + suffix)
            yield from page["items"]
            if not page.get("next_page_token"):
                return
            suffix = "?" + urllib.parse.urlencode({"page-token": page["next_page_token"]})
        raise Stop("Pagination limit")

    workflow = api("/workflow/" + WF)
    check(workflow["id"] == WF and workflow["name"] == "release-candidate"
          and workflow["status"] == "success", "Workflow mismatch")
    pid = str(uuid.UUID(workflow["pipeline_id"]))
    pipeline = api("/pipeline/" + pid)
    check(pipeline["id"] == pid and str(pipeline["number"]) == "52", "Pipeline mismatch")
    trigger = pipeline.get("trigger_parameters") or {}
    for k in ("git", "github_app"):
        for sha in ((trigger.get(k) or {}).get("checkout_sha"), trigger.get(k + ".checkout_sha")):
            check(not sha or sha == SOURCE, "Checkout mismatch")
    vcs = (pipeline.get("vcs") or {}).get("revision")
    check(not vcs or vcs == SOURCE, "VCS mismatch")
    jobs = list(pages("/workflow/" + WF + "/job"))
    check(helper["SUCCESS_JOBS"] | {"windows-package"} <=
          {j["name"] for j in jobs if j["status"] == "success"}, "Missing test evidence")
    for number, (name, job_id) in JOBS.items():
        job = api("/jobs/" + job_id)
        check(job["id"] == job_id and job["project_id"] == project.split("/")[-1]
              and job["workflow_id"] == WF and job["pipeline_id"] == pid
              and job["name"] == name and str(job["job_number"]) == str(number)
              and job["status"] == "success", "Job mismatch: " + name)

    def fetch(number, root, names):
        links = {}
        for item in pages(f"/project/{project}/{number}/artifacts"):
            path = item["path"].replace(chr(92), "/")
            if path not in {root + "/" + n for n in names}:
                continue
            name = path[len(root) + 1:]
            check(item["node_index"] == 0 and name not in links, "Ambiguous artifact")
            links[name] = item["url"]
        check(set(links) == set(names), f"Missing artifacts: {number}")
        for name in sorted(links):
            yield name, read(links[name], DLL.get(name, (BRIDGE.get(name, 8192),))[0])

    _, evidence = next(fetch(184, "mr-remote-windows-x64-test", {"distribution-provenance.txt"}))
    lines = evidence.decode("utf-8-sig").splitlines()
    check("source_commit=" + SOURCE in lines and "role=client" in lines and
          "artifact_sha256=08534656de20e81180fbf05cecc805bdc25b9950f5d14c21207a9d7eb16b68ab" in lines,
          "Source provenance mismatch")
    dest.mkdir(exist_ok=False)
    manifest = ["native_commit=" + SOURCE, "native_pipeline=52", "native_job=182",
                "bridge_job=178", "native_workflow=" + WF, "rust_tests_current_run=not_run",
                "purpose=visual homologation only; pipeline 53 Rust failure unresolved"]
    for number, root, names in [(182, "rust-core-artifact", set(DLL) | set(META)),
                                (178, "bridge-artifact", BRIDGE)]:
        for name, data in fetch(number, root, names):
            digest = verify_file(name, data)
            target = dest / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("xb") as f:
                f.write(data)
            manifest.append(name + "=" + digest)
    (dest / "visual-inputs.txt").write_text("\n".join(manifest) + "\n", encoding="ascii")
    print("CLIENT_VISUAL_INPUTS_OK pipeline=52 jobs=178,182,184")


if __name__ == "__main__":
    try:
        token = os.environ.pop("MRDESK_ARTIFACT_TOKEN", "")
        check(token, "MRDESK_ARTIFACT_TOKEN unavailable")
        verify_tree()
        recover(token, Path(".mr-visual-input"))
    except Stop as exc:
        sys.exit(str(exc))
    except urllib.error.HTTPError as exc:
        sys.exit("Artifact API HTTP " + str(exc.code))
    except Exception as exc:
        sys.exit("Recovery stopped: " + type(exc).__name__)
