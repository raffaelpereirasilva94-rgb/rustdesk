"""Opt-in stable MSI provisioning; modifies only the disposable WiX workspace.

The existing signed GateTool is embedded as an MSI Binary, not installed into
the payload. Explicit opt-in adds the pinned public root, never a private key.
"""
import argparse
import hashlib
from pathlib import Path
from xml.etree import ElementTree as ET

CERT_SHA256 = "bb59fb9e670de2278a78e48a4c4c3e2ccc029f538200aaedb83fcb3274d87ea4"
GATE_SHA256 = "8dc2d0b1c891bb2ab17808c37655795e2b2ae48fc4243173b476b4039217b3b6"
GATE_ID = "MRDeskBootstrapGateTool"
CONSENT = "MRDESK_TRUST_PRODUCTION"
CONDITION = 'NOT (REMOVE~="ALL")'
ACTIONS = ("MRDeskBootstrapPrepare", "MRDeskBootstrapRollback",
           "MRDeskBootstrapTrust", "MRDeskBootstrapGate")
NS = {"w": "http://wixtoolset.org/schemas/v4/wxs"}

def replace_once(text, anchor, replacement):
    if text.count(anchor) != 1:
        raise ValueError(f"unexpected bootstrap anchor: {anchor}")
    return text.replace(anchor, replacement, 1)

def pinned(path, expected):
    data = Path(path).read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError("bootstrap artifact digest mismatch")
    return data

def prepare_workspace(base, gate, cert):
    base = Path(base)
    public = pinned(cert, CERT_SHA256)
    gate_bytes = pinned(gate, GATE_SHA256)
    package = base / "Package" / "Package.wxs"
    dialog = base / "Package" / "UI" / "MyInstallDirDlg.wxs"
    vcx = base / "CustomActions" / "CustomActions.vcxproj"
    exports = base / "CustomActions" / "CustomActions.def"
    header = base / "CustomActions" / "MRDeskProductionCertificate.h"
    tool = base / "Package" / "MRDeskBootstrapGateTool.exe"
    if header.exists() or tool.exists():
        raise ValueError("bootstrap workspace already prepared")

    p = package.read_text(encoding="utf-8-sig")
    if "MRDeskPayloadCatalog" not in p or "MRDESK_SAME_VERSION_FOUND" not in p or GATE_ID in p:
        raise ValueError("bootstrap requires existing cooperative stable packaging")
    binary = '\t\t<Binary Id="MRDeskBootstrapGateTool" SourceFile="MRDeskBootstrapGateTool.exe" />'
    declarations = [
        '\t\t<Property Id="MRDESK_TRUST_PRODUCTION" Secure="yes" />',
        binary,
        '\t\t<CustomAction Id="MRDeskBootstrapPrepare" DllEntry="MRDeskBootstrapPrepare" BinaryRef="Custom_Actions_Dll" Execute="immediate" Impersonate="yes" Return="check" />',
        '\t\t<CustomAction Id="MRDeskBootstrapRollback" DllEntry="MRDeskBootstrapRollback" BinaryRef="Custom_Actions_Dll" Execute="rollback" Impersonate="no" Return="check" />',
        '\t\t<CustomAction Id="MRDeskBootstrapTrust" DllEntry="MRDeskBootstrapTrust" BinaryRef="Custom_Actions_Dll" Execute="deferred" Impersonate="no" Return="check" />',
        '\t\t<CustomAction Id="MRDeskBootstrapGate" BinaryRef="MRDeskBootstrapGateTool" ExeCommand="--provision" Execute="deferred" Impersonate="no" Return="check" />',
    ]
    p = replace_once(p, '\t\t<InstallExecuteSequence>',
                     "\n".join(declarations) + '\n\t\t<InstallExecuteSequence>')
    # All actions run before StartServices; reverse anchors impose a strict
    # ordering. The actual MSI table is independently checked after WiX.
    sequences = []
    for action, before in zip(ACTIONS, (*ACTIONS[1:], "StartServices")):
        sequences.append(f'\t\t\t<Custom Action="{action}" Before="{before}" Condition="NOT (REMOVE~=&quot;ALL&quot;)" />')
    p = replace_once(p, '\t\t\t<InstallValidate />',
                     '\t\t\t<InstallValidate />\n' + "\n".join(sequences))
    d = dialog.read_text(encoding="utf-8-sig")
    for before, after in (('Y="140"', 'Y="120"'), ('Y="160"', 'Y="140"'), ('Y="180"', 'Y="160"')):
        d = replace_once(d, before, after)
    d = replace_once(d, "            </Dialog>", '''                <Control Id="MRDeskTrustNotice" Type="Text" X="20" Y="180" Width="332" Height="30" Text="Primeira instalacao: o certificado publico interno da MR Automacao sera adicionado as raizes confiaveis do computador. Confirme o SHA-256 do instalador com o TI antes de autorizar." />
                <Control Id="MRDeskTrustConsent" Type="CheckBox" X="20" Y="213" Width="332" Height="17" Property="MRDESK_TRUST_PRODUCTION" CheckBoxValue="1" Text="Autorizo confiar no certificado de producao" />
            </Dialog>''')
    v = vcx.read_text(encoding="utf-8-sig")
    anchor = '    <ClCompile Include="CustomActions.cpp" />'
    v = replace_once(v, anchor, anchor + '\n    <ClCompile Include="MRDeskBootstrap.cpp" />')
    e = exports.read_text(encoding="ascii")
    if any(action in e for action in ACTIONS):
        raise ValueError("bootstrap exports already exist")
    e += "\n" + "\n".join("    " + a for a in ACTIONS[:3]) + "\n"
    for xml in (p, d, v):
        ET.fromstring(xml)
    if not (base / "CustomActions" / "MRDeskBootstrap.cpp").is_file():
        raise ValueError("bootstrap native source missing")
    package.write_text(p, encoding="utf-8-sig")
    dialog.write_text(d, encoding="utf-8")
    vcx.write_text(v, encoding="utf-8")
    exports.write_text(e, encoding="ascii")
    header.write_text("#pragma once\nstatic constexpr unsigned char kMRDeskProductionDer[] = {\n"
                      + ",".join(f"0x{x:02x}" for x in public) + "\n};\n", encoding="ascii")
    tool.write_bytes(gate_bytes)
    print("MRDESK_BOOTSTRAP_TEMPLATE_OK")

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("base", type=Path)
    parser.add_argument("gate", type=Path)
    parser.add_argument("certificate", type=Path)
    args = parser.parse_args()
    prepare_workspace(args.base, args.gate, args.certificate)
