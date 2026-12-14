#!/usr/bin/env python3
"""Compare the app and extension Info.plist of two .ipa files, to check one installs over the other.

Usage: compare-ipa-plists.py OLD.ipa NEW.ipa
Fails if a bundle id, App Group, version or set of extensions differs, or the build number does not rise.
Toolchain keys (DT*, BuildMachineOSBuild) differ between runners and are listed but not judged.
"""
import plistlib
import sys
import zipfile

SAME = ("CFBundleIdentifier", "CFBundleExecutable", "CFBundleShortVersionString", "AppGroupIdentifier",
        "MinimumOSVersion")


def plists(path):
    found = {}
    with zipfile.ZipFile(path) as ipa:
        for name in ipa.namelist():
            parts = name.split("/")
            is_app = len(parts) == 3 and parts[1].endswith(".app")
            is_extension = len(parts) == 5 and parts[2] == "PlugIns"
            if parts[0] == "Payload" and parts[-1] == "Info.plist" and (is_app or is_extension):
                found["/".join(parts[1:])] = plistlib.loads(ipa.read(name))
    return found


old, new = plists(sys.argv[1]), plists(sys.argv[2])
problems = []
if sorted(old) != sorted(new):
    problems.append(f"bundles differ: {sorted(old)} vs {sorted(new)}")
for bundle in sorted(set(old) & set(new)):
    a, b = old[bundle], new[bundle]
    print(f"== {bundle}")
    for key in SAME + ("CFBundleVersion",):
        print(f"   {key}: {a.get(key)} -> {b.get(key)}")
    changed = sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k))
    print(f"   keys that differ: {', '.join(changed) or 'none'}")
    problems += [f"{bundle}: {key} changed" for key in SAME if a.get(key) != b.get(key)]
    if int(b["CFBundleVersion"]) <= int(a["CFBundleVersion"]):
        problems.append(f"{bundle}: build number does not rise")
if not old:
    problems.append("no Info.plist found")
if problems:
    sys.exit("\n".join(problems))
print("Installs over the previous build.")
