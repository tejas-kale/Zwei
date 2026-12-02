#!/usr/bin/python3
"""Check notification extension metadata in a built plist or exported IPA."""

import plistlib
import sys
import zipfile
from pathlib import Path


path = Path(sys.argv[1])
if path.suffix == ".ipa":
    with zipfile.ZipFile(path) as package:
        entries = [
            name for name in package.namelist()
            if name.endswith("/NotificationService.appex/Info.plist")
        ]
        if len(entries) != 1:
            sys.exit("FAIL: expected one NotificationService.appex/Info.plist")
        metadata = plistlib.loads(package.read(entries[0]))
else:
    with path.open("rb") as source:
        metadata = plistlib.load(source)

name = metadata.get("CFBundleDisplayName")
if not isinstance(name, str) or not name.strip() or "$(" in name:
    sys.exit("FAIL: NotificationService.appex missing CFBundleDisplayName (90360)")
print(f"PASS: NotificationService.appex CFBundleDisplayName = {name}")
