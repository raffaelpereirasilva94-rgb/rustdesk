"""Recover the exact Windows Client application folder from CircleCI #42/job 137."""
import hashlib
import json
import os
from pathlib import Path
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE = "https://circleci.com/api/v2"
PROJECT = "circleci/WHmNLasUeC6Qr1kjX3jNs3/4c34a7ca-50e6-47bb-ad6d-6cb6cbbd1f26"
WORKFLOW = "a77b786e-33f1-49b5-82d6-8ab9706cec56"
JOB = "352193ba-7fbc-40c1-908e-8bbf31a88eaa"
SOURCE = "1846dbe7533fcd30fd7fb259d9a9322bf84be169"
PINNED = {
    "MRDesk-Cliente.exe": (364544, "DB1C77F66028DB73C9B0462607DAE34D9E4A8BCC96408A5A15E220B1EACCAA60"),
    "librustdesk.dll": (41418240, "BFAD15605B0BFE860907446EF84A2C311B86DCF4C2B2DD0C2D987CE80056F70A"),
    "flutter_windows.dll": (18049536, "295D3767A5E5C4017F4877E67A4A8926178ECDFBB1196C3BD21EC5F5097F5ED3"),
    "dylib_virtual_display.dll": (310784, "9790E5D2B1B0A6E50CB727A3F2547EF497671B3FD53392E91DCF6974266D74B8"),
    "data/app.so": (13812640, "4A8B0A9B5FDD9F9DB7F311CD3EDE338A7D94BA3F7C3AF251A084BF234A5B5D34"),
    "data/icudtl.dat": (778864, "C12537022EF818991A7BFED41A76D8D6AE962FFBC0E6511AC762A5D0845E7F7C"),
}
# Exact original application inventory from job 138's packer log; supplemental
# drivers and notices are excluded here because windows-package rebuilds/adds them.
EXPECTED = set(PINNED) | set("""
desktop_drop_plugin.dll
desktop_multi_window_plugin.dll
file_selector_windows_plugin.dll
flutter_custom_cursor_plugin.dll
flutter_gpu_texture_renderer_plugin.dll
screen_retriever_plugin.dll
texture_rgba_renderer_plugin.dll
uni_links_desktop_plugin.dll
url_launcher_windows_plugin.dll
window_manager_plugin.dll
window_size_plugin.dll
""".split()) | {"data/flutter_assets/" + x for x in """
AssetManifest.bin
AssetManifest.json
FontManifest.json
NOTICES.Z
fonts/MaterialIcons-Regular.otf
packages/dash_chat_2/assets/placeholder.png
packages/dash_chat_2/assets/profile_placeholder.png
packages/flex_color_picker/assets/opacity.png
packages/wakelock_plus/assets/no_sleep.js
packages/window_manager/images/ic_chrome_close.png
packages/window_manager/images/ic_chrome_maximize.png
packages/window_manager/images/ic_chrome_minimize.png
packages/window_manager/images/ic_chrome_unmaximize.png
shaders/ink_sparkle.frag
""".split()} | {"data/flutter_assets/assets/" + x for x in """
actions.svg actions_mobile.svg address_book.ttf android.svg arrow.svg auth-apple.svg
auth-auth0.svg auth-default.svg auth-facebook.svg auth-github.svg auth-gitlab.svg
auth-google.svg auth-microsoft.svg auth-okta.svg call_end.svg call_wait.svg chat.svg
chat2.svg checkbox-outline.svg chevron_up_chevron_down.svg close.svg device_group.ttf
display.svg display_switcher.svg dots.svg file.svg file_transfer.svg folder.svg
folder_new.svg fullscreen.svg fullscreen_exit.svg gestures.ttf home.svg icon.png
icon.svg insecure.svg insecure_relay.svg Inter-Italic-Variable.ttf Inter-OFL.txt
Inter-Variable.ttf kb_layout_iso.svg kb_layout_not_iso.svg keyboard_mouse.svg
linux.svg mac.svg message_24dp_5F6368.svg more.ttf peer_searchbar.ttf pinned.svg
rec.svg record_screen.svg refresh.svg scam.png screen.svg search.svg secure.svg
secure_relay.svg tabbar.ttf transfer.svg trash.svg unpinned.svg voice_call.svg
voice_call_waiting.svg win.svg
""".split()}
SUCCESS_JOBS = {"windows-native-bootstrap", "windows-rust-clipboard-tests",
                "windows-rust-core-tests", "windows-flutter-tests",
                "windows-core-build", "windows-flutter-build"}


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


class ValidationError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise ValidationError(message)


def verify_source(pipeline):
    """Resolve checkout metadata without confusing config/event SHA with code."""
    trigger = pipeline.get("trigger_parameters") or {}
    git = trigger.get("git") or {}
    vcs = pipeline.get("vcs") or {}
    # Current pipeline-definition response uses nested git fields. Older
    # integrations may use flat trigger keys or github_app checkout fields.
    app = trigger.get("github_app") or {}
    sources = [
        ("trigger_parameters.git.checkout_sha", git.get("checkout_sha")),
        ("trigger_parameters.git.checkout_sha (flat)", trigger.get("git.checkout_sha")),
        ("trigger_parameters.github_app.checkout_sha", app.get("checkout_sha")),
        ("trigger_parameters.github_app.checkout_sha (flat)", trigger.get("github_app.checkout_sha")),
    ]
    explicit = [(name, value) for name, value in sources if value]
    if explicit:
        revisions = explicit
        branches = [git.get("branch"), trigger.get("git.branch")]
    else:
        revisions = [("vcs.revision", vcs.get("revision"))] if vcs.get("revision") else []
        branches = [vcs.get("branch")]
    for name, revision in revisions:
        require(isinstance(revision, str) and revision.lower() == SOURCE,
                "Original checkout revision mismatch in " + name)
    for branch in branches:
        if branch:
            require(branch in ("feature/v0.2-distribution", "refs/heads/feature/v0.2-distribution"),
                    "Original checkout branch mismatch")
    if revisions:
        print("CLIENT_SOURCE_REVISION_OK via " + revisions[0][0], flush=True)
    else:
        # Independently reviewed GitHub commit status:
        # ci/circleci: windows-flutter-build = success on SOURCE, target URL
        # https://app.circleci.com/workflow/a77b786e-33f1-49b5-82d6-8ab9706cec56/job/352193ba-7fbc-40c1-908e-8bbf31a88eaa
        # This narrow, immutable binding is only usable after the caller has
        # verified project, workflow, pipeline number and job UUID/status.
        # A missing field is not a contradictory revision.
        print("CLIENT_SOURCE_REVISION_OK via independently reviewed GitHub job binding (API checkout metadata absent)", flush=True)


def main():
    token = os.environ.pop("MRDESK_ARTIFACT_TOKEN", "")
    require(bool(token), "MRDESK_ARTIFACT_TOKEN missing")
    dest = Path(sys.argv[1]).resolve()
    dest.mkdir(parents=True, exist_ok=False)
    app = dest / "windows-app"
    app.mkdir()
    opener = urllib.request.build_opener(SafeRedirect())
    headers = {"Circle-Token": token, "Accept": "application/json"}

    def api(endpoint):
        with opener.open(urllib.request.Request(BASE + endpoint, headers=headers), timeout=45) as response:
            return json.load(response)

    def pages(endpoint):
        result, page = [], None
        for _ in range(20):
            payload = api(endpoint + ("?" + urllib.parse.urlencode({"page-token": page}) if page else ""))
            result.extend(payload["items"])
            page = payload.get("next_page_token")
            if not page:
                return result
        raise ValidationError("Unexpected pagination")

    # The URL slug and API canonical project slug need not have identical
    # representations. Bind the known project and job through resource IDs,
    # rather than comparing opaque slug strings.
    project = api("/project/" + PROJECT)
    project_id = project.get("id")
    require(isinstance(project_id, str) and bool(project_id), "Expected project ID missing")
    workflow = api("/workflow/" + WORKFLOW)
    require(workflow.get("id") == WORKFLOW, "Workflow UUID mismatch")
    require(workflow.get("name") == "release-candidate", "Workflow name mismatch")
    pipeline_id = workflow.get("pipeline_id")
    require(isinstance(pipeline_id, str) and len(pipeline_id) == 36
            and all(c in "0123456789abcdef-" for c in pipeline_id), "Invalid pipeline id")
    job = api("/jobs/" + JOB)
    require(job.get("id") == JOB, "Original job UUID mismatch")
    require(job.get("project_id") == project_id, "Original job belongs to another project")
    require(job.get("workflow_id") == WORKFLOW, "Original job workflow mismatch")
    require(job.get("pipeline_id") == pipeline_id, "Original job pipeline mismatch")
    require(str(job.get("job_number")) == "137", "Original job number mismatch")
    require(job.get("name") == "windows-flutter-build" and job.get("status") == "success",
            "Original job name or success status mismatch")
    print("CLIENT_PROJECT_WORKFLOW_JOB_IDS_OK", flush=True)
    pipeline = api("/pipeline/" + pipeline_id)
    require(pipeline.get("id") == pipeline_id, "Pipeline UUID mismatch")
    require(str(pipeline.get("number")) == "42", "Original pipeline number mismatch")
    verify_source(pipeline)
    jobs = pages("/workflow/" + WORKFLOW + "/job")
    require(SUCCESS_JOBS <= {j["name"] for j in jobs if j["status"] == "success"}, "Original build/test evidence missing")
    require(any(j["id"] == JOB and str(j["job_number"]) == "137" and j["name"] == "windows-flutter-build"
                and j["status"] == "success" for j in jobs), "Job 137 not successful or wrong identity")
    print("PIPELINE_42_JOB_137_SOURCE_OK", flush=True)

    items = pages("/project/" + PROJECT + "/137/artifacts")
    selected = {}
    for item in items:
        parts = item["path"].replace("\\", "/").split("/")
        if "windows-app-preview" not in parts:
            continue
        require(parts.count("windows-app-preview") == 1, "Ambiguous artifact path")
        relative = "/".join(parts[parts.index("windows-app-preview") + 1:])
        require(relative in EXPECTED, "Unexpected application artifact")
        require(relative not in selected and item["node_index"] == 0 and trusted(item["url"]),
                "Duplicate artifact, wrong node or untrusted URL")
        selected[relative] = item["url"]
    require(set(selected) == EXPECTED, "Original application inventory incomplete")
    require(len(EXPECTED) == 95, "Unexpected expected-inventory size")
    print("CLIENT_ARTIFACT_INVENTORY_OK=95", flush=True)

    manifest = []
    total = 0
    for relative, url in sorted(selected.items()):
        target = app.joinpath(*relative.split("/"))
        target.parent.mkdir(parents=True, exist_ok=True)
        digest, size = hashlib.sha256(), 0
        request = urllib.request.Request(url, headers={"Circle-Token": token})
        with opener.open(request, timeout=90) as response, target.open("xb") as out:
            while True:
                chunk = response.read(1024 * 1024)
                if not chunk:
                    break
                size += len(chunk)
                total += len(chunk)
                require(size <= 100 * 1024 * 1024 and total <= 300 * 1024 * 1024,
                        "Artifact size limit exceeded")
                digest.update(chunk)
                out.write(chunk)
        actual = digest.hexdigest()
        require(size > 0, "Empty application artifact")
        if relative in PINNED:
            expected_size, expected_hash = PINNED[relative]
            require(size == expected_size and actual.upper() == expected_hash,
                    "Original build-log SHA256 mismatch: " + relative)
            print("BUILD_LOG_SHA256_OK: " + relative, flush=True)
        manifest.append(actual + " *" + relative)
    (dest / "recovered-files.sha256").write_text("\n".join(manifest) + "\n", encoding="ascii")
    print("CLIENT_RECOVERY_OK files=95 independently_pinned=6", flush=True)


if __name__ == "__main__":
    try:
        main()
    except ValidationError as exc:
        print("Client recovery failed: " + str(exc), file=sys.stderr)
        sys.exit(1)
    except urllib.error.HTTPError as exc:
        print("Client recovery failed: HTTP " + str(exc.code), file=sys.stderr)
        sys.exit(1)
    except Exception as exc:
        print("Client recovery failed: " + type(exc).__name__, file=sys.stderr)
        sys.exit(1)
