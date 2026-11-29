#!/usr/bin/env python3
"""Build the GUI release catalog from verified immutable mirror archives."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile
import sys

VERSION = re.compile(r"^(\d+)\.(\d+)\.(\d+)(?:-canary\.(\d+))?$")
PACKAGES = ("forkop", "luci-app-forkop", "luci-i18n-forkop-ru")
LITE_PACKAGES = ("forkop-lite", "luci-app-forkop-lite", "luci-i18n-forkop-lite-ru")


def build_catalog(root, edition="full"):
    packages = LITE_PACKAGES if edition == "lite" else PACKAGES
    base = "/forkop/lite/updates/" if edition == "lite" else "/forkop/updates/"
    releases = []
    for manifest in sorted(root.glob("**/release.json")):
        relative = manifest.relative_to(root).as_posix()
        if not (relative.startswith("releases/") or relative.startswith("canary/releases/")):
            continue
        try:
            release = json.loads(manifest.read_text())
            version = release["tag_name"]
            match = VERSION.fullmatch(version)
            if not match or manifest.parent.name != version:
                continue
            if release.get("edition", "full") != edition:
                raise ValueError("Release edition mismatch")
            needs_xrust_pin = int(match[1]) >= 3
            xrust_version = release.get("xrust_version")
            if needs_xrust_pin and (
                not isinstance(xrust_version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", xrust_version)
            ):
                raise ValueError("Expected an exact Xrust version")
            if edition == "lite":
                channel = "canary" if match[4] else "stable"
                path = f"canary/releases/{version}/release.json" if match[4] else f"releases/{version}/release.json"
                revision = release.get("xrust_revision")
                if (not needs_xrust_pin or relative != path or release.get("channel") != channel or
                        type(revision) is not int or revision < 1):
                    raise ValueError("Invalid Lite archive path, channel or revision")
                if {a["name"] for a in release["assets"]} != {
                    f"{package}_{version}.{ext}" for package in packages for ext in ("apk", "ipk")
                } or len(release["assets"]) != 6:
                    raise ValueError("Expected six Lite release assets")
            assets = []
            for ext in ("apk", "ipk"):
                if not any(a.get("name", "").endswith("." + ext) for a in release["assets"]):
                    continue
                group = []
                for package in packages:
                    name = f"{package}_{version}.{ext}"
                    metadata = next(a for a in release["assets"] if a["name"] == name)
                    path = manifest.parent / name
                    if edition == "lite" and path.is_symlink():
                        raise ValueError(f"Invalid Lite package path: {path}")
                    expected = metadata.get("sha256", "")
                    actual = hashlib.sha256(path.read_bytes()).hexdigest()
                    if actual != expected:
                        raise ValueError(f"Checksum mismatch: {path}")
                    group.append({"name": name, "sha256": actual,
                        "browser_download_url": base + path.relative_to(root).as_posix()})
                assets.extend(group)
            if not assets:
                continue
            entry = {"tag_name": version, "channel": "canary" if match[4] else "stable",
                "html_url": base + manifest.parent.relative_to(root).as_posix() + "/",
                "assets": assets}
            if needs_xrust_pin:
                entry["xrust_version"] = xrust_version
            if edition == "lite":
                entry.update(edition=edition, xrust_revision=revision)
            releases.append(entry)
        except (OSError, ValueError, KeyError, StopIteration, TypeError) as error:
            print(f"Skipping {manifest}: {error}", file=sys.stderr)
    def version_key(release):
        match = VERSION.fullmatch(release["tag_name"])
        return (*map(int, match.groups()[:3]), match[4] is None, int(match[4] or 0))
    releases.sort(key=version_key, reverse=True)
    catalog = {"format": 1, "releases": releases}
    if edition == "lite":
        catalog["edition"] = edition
    return catalog


def main():
    import fcntl

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--edition", choices=("full", "lite"), default="full")
    args = parser.parse_args()
    with (args.root / ".release-catalog.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        write_catalog(args.root, parser, edition=args.edition)


def write_catalog(root, parser, edition="full"):
    catalog = build_catalog(root, edition=edition)
    if not catalog["releases"]:
        parser.error("No complete, verified releases; existing catalog was preserved")
    fd, temporary = tempfile.mkstemp(prefix=".releases-", suffix=".json", dir=root)
    try:
        with os.fdopen(fd, "w") as output:
            json.dump(catalog, output, indent=2)
            output.write("\n")
        os.chmod(temporary, 0o644)
        os.replace(temporary, root / "releases.json")
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    print(f"Published {len(catalog['releases'])} verified releases")


if __name__ == "__main__":
    main()
