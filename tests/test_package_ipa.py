"""Exercise the packer on synthetic archive fixtures, not device builds."""
import plistlib
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

PACKER = Path(__file__).resolve().parents[1] / "scripts" / "package_ipa.py"


class ArchivePackagingTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        base = Path(self.directory.name)
        self.archive = base / "OBDCollector.xcarchive"
        self.app = self.archive / "Products" / "Applications" / "OBDCollector.app"
        self.app.mkdir(parents=True)
        self.output = base / "out" / "OBDCollector-unsigned.ipa"
        self.plist = {
            "CFBundlePackageType": "APPL",
            "CFBundleIdentifier": "com.hermes.obdcollector",
            "CFBundleExecutable": "OBDCollector",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "NSBluetoothAlwaysUsageDescription": "连接蓝牙诊断适配器",
        }
        self.exe = self.app / "OBDCollector"
        # Thin arm64 executable magic/header + LC_BUILD_VERSION (platform 2 = iOS).
        self.exe.write_bytes(struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
                             + struct.pack("<6I", 0x32, 24, 2, 0xF0000, 0x1A0000, 0))
        self.exe.chmod(0o755)

    def invoke(self):
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.plist))
        return subprocess.run([sys.executable, str(PACKER), str(self.archive), str(self.output)],
                              capture_output=True, text=True, check=False)

    def assert_rejected(self, message):
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.output.exists())

    def test_preserves_bundle_layout_executable_mode_and_plist(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.output) as ipa:
            prefix = "Payload/OBDCollector.app/"
            self.assertIsNone(ipa.testzip())
            self.assertEqual(plistlib.loads(ipa.read(prefix + "Info.plist")), self.plist)
            item = ipa.getinfo(prefix + "OBDCollector")
            self.assertTrue((item.external_attr >> 16) & stat.S_IXUSR)
            self.assertEqual(ipa.read(item), self.exe.read_bytes())

    def test_rejects_simulator_platform(self):
        self.plist["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
        self.assert_rejected("iPhoneOS")

    def test_rejects_simulator_executable_even_with_device_plist(self):
        data = bytearray(self.exe.read_bytes())
        struct.pack_into("<I", data, 40, 7)  # iOS Simulator
        self.exe.write_bytes(data)
        self.assert_rejected("Mach-O iOS device platform")

    def test_rejects_missing_bluetooth_purpose(self):
        self.plist.pop("NSBluetoothAlwaysUsageDescription")
        self.assert_rejected("NSBluetoothAlwaysUsageDescription")

    def test_rejects_missing_executable(self):
        self.exe.unlink()
        self.assert_rejected("Missing executable")

    def test_rejects_embedded_signing_files(self):
        (self.app / "embedded.mobileprovision").touch()
        self.assert_rejected("Signing files")


if __name__ == "__main__":
    unittest.main()
