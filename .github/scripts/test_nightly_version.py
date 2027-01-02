import datetime
import pathlib
import re
import unittest

from nightly_version import MAX_LENGTH, nightly_pubspec

ROOT = pathlib.Path(__file__).resolve().parents[2]
SHA = "7f96f3775c7b807e44dbed2d3580bcc091a7901c"
DAY = datetime.date(2027, 1, 1)


class NightlyVersionTest(unittest.TestCase):
    def test_adds_date_and_commit_and_keeps_the_build_number(self):
        version, text = nightly_pubspec("name: x\nversion: 0.15.0+88\nfoo: 1\n", SHA, DAY)
        self.assertEqual(version, "0.15.0-20270101.g7f96f37+88")
        self.assertEqual(text, "name: x\nversion: 0.15.0-20270101.g7f96f37+88\nfoo: 1\n")

    def test_reads_the_real_pubspec(self):
        nightly_pubspec((ROOT / "pubspec.yaml").read_text(encoding="utf-8"), SHA, DAY)

    def test_limit_is_the_one_the_report_worker_enforces(self):
        worker = (ROOT / "server/report-worker/src/index.ts").read_text(encoding="utf-8")
        limit = re.search(r'str\("appVersion", (\d+)', worker).group(1)
        self.assertEqual(MAX_LENGTH, int(limit))

    def test_refuses_what_it_cannot_rewrite(self):
        for pubspec, sha in (("version: 0.15.0\n", SHA), ("version: 0.15.0+88\n", "7f96f37"),
                             ("version: 0.15.0-20270101.g7f96f37+88\n", SHA),
                             ("version: 10.100.100+10000\n", SHA)):
            with self.subTest(pubspec=pubspec, sha=sha), self.assertRaises(ValueError):
                nightly_pubspec(pubspec, sha, DAY)


if __name__ == "__main__":
    unittest.main()
