"""Static template and MSI table audit tests; no Windows installation."""
from pathlib import Path
import hashlib
import shutil
import tempfile
import unittest
from unittest.mock import patch
from xml.etree import ElementTree as ET

import mrdesk_bootstrap as b
from mrdesk_cooperative import prepare_package
from verify_mrdesk_payload import verify_bootstrap

BASE = Path(__file__).resolve().parent
DER = b"fixture DER (not a certificate)"
GATE = b"fixture GateTool (not executable)"

def digest(data):
    return hashlib.sha256(data).hexdigest()

class BootstrapTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.base = Path(self.folder.name)
        for rel in ("Package/Package.wxs", "Package/UI/MyInstallDirDlg.wxs",
                    "CustomActions/CustomActions.vcxproj", "CustomActions/CustomActions.def",
                    "CustomActions/MRDeskBootstrap.cpp"):
            dest = self.base / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(BASE / rel, dest)
        p = self.base / "Package/Package.wxs"
        old = prepare_package(p.read_text(encoding="utf-8-sig"))
        p.write_text(old.replace('<Icon Id="AppIcon"', '<Binary Id="MRDeskPayloadCatalog" SourceFile="fixture" /><Icon Id="AppIcon"'), encoding="utf-8")
        self.der = self.base / "fixture.cer"
        self.der.write_bytes(DER)
        self.gate = self.base / "fixture.exe"
        self.gate.write_bytes(GATE)
        self.patcher = patch.multiple(b, CERT_SHA256=digest(DER), GATE_SHA256=digest(GATE))
        self.patcher.start()
        self.addCleanup(self.patcher.stop)

    def prepare(self):
        b.prepare_workspace(self.base, self.gate, self.der)

    def test_template(self):
        self.prepare()
        p = ET.parse(self.base / "Package/Package.wxs")
        seq = {e.attrib["Action"]: e.attrib for e in p.findall(".//w:InstallExecuteSequence/w:Custom", b.NS)}
        for action, nxt in zip(b.ACTIONS, (*b.ACTIONS[1:], "StartServices")):
            self.assertEqual(seq[action]["Before"], nxt)
            self.assertEqual(seq[action]["Condition"], b.CONDITION)
        props = p.findall(".//w:Property[@Id='MRDESK_TRUST_PRODUCTION']", b.NS)
        self.assertEqual(len(props), 1)
        self.assertEqual(props[0].attrib, {"Id": b.CONSENT, "Secure": "yes"})
        self.assertEqual((self.base / "Package/MRDeskBootstrapGateTool.exe").read_bytes(), GATE)
        self.assertIn(",".join(f"0x{x:02x}" for x in DER), (self.base / "CustomActions/MRDeskProductionCertificate.h").read_text())
        with self.assertRaises(ValueError):
            self.prepare()

    def test_reject_wrong_gate_before_writing(self):
        self.gate.write_bytes(b"tampered")
        p = self.base / "Package/Package.wxs"
        old = p.read_bytes()
        with self.assertRaises(ValueError):
            self.prepare()
        self.assertEqual(p.read_bytes(), old)

    def test_reject_wrong_certificate_before_writing(self):
        self.der.write_bytes(b"another cert")
        p = self.base / "Package/Package.wxs"
        old = p.read_bytes()
        with self.assertRaises(ValueError):
            self.prepare()
        self.assertEqual(p.read_bytes(), old)

    def test_reject_noncooperative_template(self):
        p = self.base / "Package/Package.wxs"
        shutil.copyfile(BASE / "Package/Package.wxs", p)
        with self.assertRaises(ValueError):
            self.prepare()

    def table_fixture(self):
        types = [1, 3329, 3073, 3074]
        ca = [(name, kind, "Custom_Actions_Dll" if i != 3 else b.GATE_ID,
               name if i != 3 else "--provision")
              for i, (name, kind) in enumerate(zip(b.ACTIONS, types))]
        order = ("InstallInitialize", "InstallFiles", *b.ACTIONS, "StartServices", "InstallFinalize")
        seq = [(n, b.CONDITION if n in b.ACTIONS else "", i + 100) for i, n in enumerate(order)]
        props = [("SecureCustomProperties", b.CONSENT)]
        controls = [("MyInstallDirDlg", "MRDeskTrustConsent", "CheckBox", b.CONSENT)]
        return {"CustomAction": ca, "InstallExecuteSequence": seq, "Property": props,
                "Control": controls, b.GATE_ID: [(GATE,)], "Custom_Actions_Dll": [(b"prefix" + DER + b"suffix",)]}

    def verify(self, tables):
        def rows(sql, read):
            key = sql.split("FROM `", 1)[1].split("`", 1)[0]
            if key == "Binary":
                key = sql.rsplit("'", 2)[1]
            return [read(row) for row in tables[key]]
        verify_bootstrap(rows, lambda row,i:row[i-1], lambda row,i:row[i-1],
                         lambda row,limit:row[0], self.der)

    def test_good_msi_table(self):
        self.verify(self.table_fixture())

    def test_reject_unsafe_action(self):
        tables = self.table_fixture()
        tables["CustomAction"][2] = (b.ACTIONS[2], 1, "Custom_Actions_Dll", b.ACTIONS[2])
        with self.assertRaises(ValueError):
            self.verify(tables)

    def test_reject_default_consent(self):
        tables = self.table_fixture()
        tables["Property"].append((b.CONSENT, "1"))
        with self.assertRaises(ValueError):
            self.verify(tables)

    def test_reject_service_order(self):
        tables = self.table_fixture()
        tables["InstallExecuteSequence"][-2] = ("StartServices", "", 101)
        with self.assertRaises(ValueError):
            self.verify(tables)

    def test_reject_gate_on_uninstall(self):
        tables = self.table_fixture()
        name, _, seq = tables["InstallExecuteSequence"][5]
        tables["InstallExecuteSequence"][5] = (name, "", seq)
        with self.assertRaises(ValueError):
            self.verify(tables)

    def test_reject_wrong_embedded_gate(self):
        tables = self.table_fixture()
        tables[b.GATE_ID] = [(b"tampered",)]
        with self.assertRaises(ValueError):
            self.verify(tables)

    def test_reject_missing_der(self):
        tables = self.table_fixture()
        tables["Custom_Actions_Dll"] = [(b"no certificate here",)]
        with self.assertRaises(ValueError):
            self.verify(tables)

if __name__ == "__main__":
    unittest.main()
