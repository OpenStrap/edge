#!/usr/bin/env python3
"""Put the date and commit of a nightly in pubspec's version name.

0.15.0+88 becomes 0.15.0-20270101.g7f96f37+88. The +BUILD number stays, or the
next release could not install over the nightly.
"""

import argparse
import datetime
import pathlib
import re

# server/report-worker rejects an in-app report whose version, +BUILD included,
# is longer than this.
MAX_LENGTH = 32


def nightly_pubspec(pubspec, sha, day):
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError(f"not a full commit SHA: {sha!r}")
    found = re.findall(r"^version: *([0-9.]+)\+([0-9]+)[ \t]*$", pubspec, re.MULTILINE)
    if len(found) != 1:
        raise ValueError("pubspec must contain one version: X.Y.Z+BUILD")
    name, build = found[0]
    version = f"{name}-{day:%Y%m%d}.g{sha[:7]}+{build}"
    if len(version) > MAX_LENGTH:
        raise ValueError(f"{version} is over {MAX_LENGTH} characters")
    return version, re.sub(r"^version:.*$", f"version: {version}", pubspec, flags=re.MULTILINE)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sha")
    parser.add_argument("--pubspec", type=pathlib.Path, default=pathlib.Path("pubspec.yaml"))
    args = parser.parse_args()
    today = datetime.datetime.now(datetime.timezone.utc).date()
    new_version, text = nightly_pubspec(args.pubspec.read_text(encoding="utf-8"), args.sha, today)
    args.pubspec.write_text(text, encoding="utf-8")
    print(new_version)
