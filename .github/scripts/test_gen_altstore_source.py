"""AltStore/SideStore source generation. A tiny .ipa with a real Info.plist
stands in for the built app.

Pins the bug from #1138: the generated source and every app entry must carry an
`iconURL`, because SideStore/AltStore decode it as a required URL and reject the
whole source when it is absent — so without it the source silently never loads.
"""

from pathlib import Path
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).with_name("gen_altstore_source.py")
REPO = "OpenStrap/edge"
TAG = "v0.13.0"


class GenAltstoreSourceTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ipa = self.root / "OpenStrapEdge.ipa"
        self.out = self.root / "apps.json"
        self._write_ipa()

    def _write_ipa(self, bundle_id="wtf.openstrap.openstrap_edge",
                   version="0.13.0", min_os="15.0"):
        info = plistlib.dumps({
            "CFBundleIdentifier": bundle_id,
            "CFBundleShortVersionString": version,
            "MinimumOSVersion": min_os,
        })
        with zipfile.ZipFile(self.ipa, "w") as z:
            # The app's own Info.plist: Payload/<App>.app/Info.plist (depth 2).
            z.writestr("Payload/Runner.app/Info.plist", info)

    def _generate(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), str(self.ipa), str(self.out), REPO, TAG],
            capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(self.out.read_text())

    def test_source_and_every_app_have_a_usable_icon_url(self):
        source = self._generate()
        # Source-level icon (shown for the source itself).
        self.assertIn("iconURL", source)
        self.assertTrue(source["iconURL"].startswith("https://"), source["iconURL"])
        # The required one: AltStore/SideStore throw when an app entry omits it.
        self.assertTrue(source["apps"], "no apps in source")
        for app in source["apps"]:
            self.assertIn("iconURL", app)
            url = app["iconURL"]
            self.assertTrue(url.startswith("https://"), url)
            self.assertTrue(url.lower().endswith(".png"), url)

    def test_keeps_the_fields_that_already_shipped(self):
        source = self._generate()
        self.assertEqual(source["name"], "OpenStrap Edge")
        app = source["apps"][0]
        self.assertEqual(app["bundleIdentifier"], "wtf.openstrap.openstrap_edge")
        version = app["versions"][0]
        self.assertEqual(version["version"], "0.13.0")
        self.assertEqual(version["minOSVersion"], "15.0")
        # Exact URL, not just "contains the tag": a wrong host or path that still
        # carried the tag would otherwise slip through this regression guard.
        self.assertEqual(
            version["downloadURL"],
            f"https://github.com/{REPO}/releases/download/{TAG}/{self.ipa.name}")
        # The size must be the real .ipa's bytes, not merely equal to app["size"]
        # (both could be an identical wrong value, e.g. 0).
        ipa_size = self.ipa.stat().st_size
        self.assertEqual(version["size"], ipa_size)
        self.assertEqual(app["size"], ipa_size)


if __name__ == "__main__":
    unittest.main()
