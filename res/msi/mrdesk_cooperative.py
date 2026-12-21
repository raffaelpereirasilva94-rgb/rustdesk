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


# Keep the normal package template unchanged: the stricter version policy is
# applied only to the disposable cooperative MRDesk packaging workspace.
SAME_VERSION_PROPERTY = "MRDESK_SAME_VERSION_FOUND"
SAME_VERSION_CONDITION = f"Installed OR NOT {SAME_VERSION_PROPERTY}"


def prepare_package(text):
    """Restore mandatory validation and reject a different MSI of equal version."""
    root = root_of(text)
    packages = root.findall("w:Package", NS)
    if len(packages) != 1:
        raise ValueError("unexpected MRDesk package structure")
    package = packages[0]
    if (package.get("Version") != "$(var.Version)"
            or package.get("UpgradeCode") != "$(var.UpgradeCode)"):
        raise ValueError("unexpected MRDesk package identity")
    validators = package.findall("w:InstallExecuteSequence/w:InstallValidate", NS)
    upgrades = package.findall("w:MajorUpgrade", NS)
    if (len(validators) != 1 or validators[0].attrib != {"Condition": "NOT Installed"}
            or len(upgrades) != 1 or upgrades[0].attrib != {
                "DowngradeErrorMessage": "!(loc.DowngradeError)",
                "Schedule": "afterInstallInitialize",
                "AllowSameVersionUpgrades": "yes",
            } or package.findall("w:Upgrade", NS)
            or SAME_VERSION_PROPERTY in text):
        raise ValueError("unexpected or already modified package upgrade policy")

    old_validate = (
        '\t\t\t<!--Only do InstallValidate if is not Uninstall-->\n'
        '\t\t\t<!--<InstallValidate Condition="NOT (Installed AND REMOVE AND NOT UPGRADINGPRODUCTCODE )" />-->\n'
        '\t\t\t<!--Only do InstallValidate if is Install-->\n'
        '\t\t\t<InstallValidate Condition="NOT Installed" />'
    )
    old_upgrade = (
        '\t\t<MajorUpgrade DowngradeErrorMessage="!(loc.DowngradeError)"'
        ' Schedule="afterInstallInitialize" AllowSameVersionUpgrades="yes" />'
    )
    new_upgrade = (
        '\t\t<MajorUpgrade DowngradeErrorMessage="!(loc.DowngradeError)"'
        ' Schedule="afterInstallInitialize" AllowSameVersionUpgrades="no" />\n'
        '\t\t<!-- Detect, but never remove, a different product at the same version. -->\n'
        '\t\t<Upgrade Id="$(var.UpgradeCode)">\n'
        '\t\t\t<UpgradeVersion Minimum="$(var.Version)" Maximum="$(var.Version)"'
        ' IncludeMinimum="yes" IncludeMaximum="yes" OnlyDetect="yes"'
        f' Property="{SAME_VERSION_PROPERTY}" />\n'
        '\t\t</Upgrade>\n'
        f'\t\t<Launch Condition="{SAME_VERSION_CONDITION}"'
        ' Message="A different MRDesk package with the same version is already installed.'
        ' Use the installed package for maintenance or install a newer version." />'
    )
    if text.count(old_validate) != 1 or text.count(old_upgrade) != 1:
        raise ValueError("unexpected MRDesk package policy anchors")
    candidate = text.replace(old_validate, '\t\t\t<InstallValidate />', 1)
    candidate = candidate.replace(old_upgrade, new_upgrade, 1)

    package = root_of(candidate).find("w:Package", NS)
    validator = package.find("w:InstallExecuteSequence/w:InstallValidate", NS)
    upgrade = package.find("w:MajorUpgrade", NS)
    detect = package.findall("w:Upgrade/w:UpgradeVersion", NS)
    launch = [node for node in package.findall("w:Launch", NS)
              if node.get("Condition") == SAME_VERSION_CONDITION]
    if (validator.attrib or upgrade.get("AllowSameVersionUpgrades") != "no"
            or upgrade.get("Schedule") != "afterInstallInitialize"
            or len(detect) != 1 or detect[0].attrib != {
                "Minimum": "$(var.Version)", "Maximum": "$(var.Version)",
                "IncludeMinimum": "yes", "IncludeMaximum": "yes",
                "OnlyDetect": "yes", "Property": SAME_VERSION_PROPERTY,
            } or len(launch) != 1):
        raise ValueError("MRDesk package policy rewrite incomplete")
    return candidate


def prepare_workspace(base):
    """Rewrite only the disposable cooperative MSI templates."""
    package = Path(base) / "Package" / "Package.wxs"
    target = Path(base) / "Package" / "Components" / "RustDesk.wxs"
    package_candidate = prepare_package(package.read_text(encoding="utf-8"))
    component_candidate = prepare_component(target.read_text(encoding="utf-8"))
    # Both transformations must succeed before either template is written.
    package.write_text(package_candidate, encoding="utf-8")
    target.write_text(component_candidate, encoding="utf-8")
    print("MRDESK_COOPERATIVE_MSI_TEMPLATE_OK (lab variant; not homologated)")
    print("MRDESK_COOPERATIVE_UPGRADE_POLICY_OK")
