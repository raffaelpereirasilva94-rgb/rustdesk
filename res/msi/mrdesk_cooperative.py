"""Opt-in WiX preparation for an always-running MRDesk technician lab baseline.

Not the default package. Never edits a cached/installed MSI. Apply only inside
the existing disposable packaging workspace before WiX compilation.
The automatic updater remains disabled until old/new package compatibility,
service preferences, process quiescence and worker replacement are homologated.
"""
import re
from pathlib import Path
from xml.etree import ElementTree as ET

NS = {"w": "http://wixtoolset.org/schemas/v4/wxs"}
# Remove actual scheduled actions, not just rename their identifiers.
# Definitions remain available to existing UI references in the template.
LEGACY = frozenset({
    "TerminateProcesses", "TerminateBrokers", "TryStopDeleteService",
    "CreateStartService", "TryDeleteStartupShortcut",
    "LaunchApp", "LaunchAppTray",
})
SERVICE_XML = (
    '\t\t\t\t<ServiceInstall Id="MRDesk.Cooperative.Service" '
    'Name="$(var.Product)" DisplayName="$(var.Product) Service" '
    'Arguments="--service" Type="ownProcess" Start="auto" '
    'ErrorControl="normal" Vital="yes" />\n'
    '\t\t\t\t<ServiceControl Id="MRDesk.Cooperative.Control" '
    'Name="$(var.Product)" Start="install" Stop="both" '
    'Remove="uninstall" Wait="yes" />\n'
)


def root_of(text):
    return ET.fromstring(text)


def base_action(name):
    return name.split(".", 1)[0]


def prepare_component(text):
    """Pure transformation; refuse unknown or already modified templates."""
    root = root_of(text)
    seqs = root.findall(".//w:InstallExecuteSequence", NS)
    components = root.findall(".//w:Component[@Id='App.exe']", NS)
    if len(seqs) != 1 or len(components) != 1:
        raise ValueError("unexpected MRDesk WiX structure")
    component = components[0]
    files = component.findall("w:File[@Id='App.exe']", NS)
    if len(files) != 1 or files[0].get("KeyPath") != "yes":
        raise ValueError("unexpected service executable key path")
    if component.findall("w:ServiceInstall", NS) or component.findall("w:ServiceControl", NS):
        raise ValueError("service controls already present")
    expected = [n.get("Action") for n in seqs[0].findall("w:Custom", NS)
                if base_action(n.get("Action", "")) in LEGACY]
    if not LEGACY.issubset(expected) or len(expected) != len(set(expected)):
        raise ValueError("unexpected legacy action inventory")

    def remove_action(match):
        line = match.group(0)
        action = match.group(1)
        if base_action(action) in LEGACY:
            removed.append(action)
            return ""
        return line

    removed = []
    candidate = re.sub(
        r'^[ \t]*<Custom Action="([^"]+)"[^\n]*?/>[ \t]*\r?\n',
        remove_action, text, flags=re.MULTILINE,
    )
    if sorted(removed) != sorted(expected):
        raise ValueError("legacy action rewrite incomplete")
    anchor = "\t\t\t\t</File>\n"
    if candidate.count(anchor) != 1:
        raise ValueError("unexpected executable component anchor")
    candidate = candidate.replace(anchor, anchor + SERVICE_XML, 1)

    result = root_of(candidate)
    seq = result.find(".//w:InstallExecuteSequence", NS)
    for action in seq.findall("w:Custom", NS):
        if base_action(action.get("Action", "")) in LEGACY:
            raise ValueError("legacy action still scheduled")
        for attr in ("Before", "After"):
            if base_action(action.get(attr, "")) in LEGACY:
                raise ValueError("remaining sequence depends on removed action: "
                                 + action.get("Action", ""))
    app = result.find(".//w:Component[@Id='App.exe']", NS)
    if len(app.findall("w:ServiceInstall", NS)) != 1 or len(app.findall("w:ServiceControl", NS)) != 1:
        raise ValueError("native service rows missing")
    return candidate


def prepare_workspace(base):
    """Rewrite only the copy of RustDesk.wxs used for a laboratory MSI."""
    target = Path(base) / "Package" / "Components" / "RustDesk.wxs"
    original = target.read_text(encoding="utf-8")
    candidate = prepare_component(original)
    target.write_text(candidate, encoding="utf-8")
    print("MRDESK_COOPERATIVE_MSI_TEMPLATE_OK (lab variant; not homologated)")
