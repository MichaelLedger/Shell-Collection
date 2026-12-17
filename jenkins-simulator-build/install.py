#!/usr/bin/env python3
import argparse
import hashlib
import json
import plistlib
import subprocess
import sys
import tempfile
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SUFFIX = "-Simulator-arm64.app"


def select_device(udid):
    data = subprocess.check_output(
        ["xcrun", "simctl", "list", "devices", "available", "-j"]
    )
    devices = [
        d for runtime, group in json.loads(data)["devices"].items()
        if ".iOS-" in runtime for d in group
    ]
    if udid:
        matches = [d for d in devices if d["udid"].lower() == udid.lower()]
    else:
        matches = [d for d in devices if d["state"] == "Booted"]

    if len(matches) != 1:
        for d in devices:
            print(f'{d["udid"]}  {d["name"]} ({d["state"]})', file=sys.stderr)
        sys.exit("No unique target. Run again with --device UDID.")

    device = matches[0]
    print(f'Target: {device["name"]} ({device["udid"]})', flush=True)
    subprocess.run(
        ["xcrun", "simctl", "bootstatus", device["udid"], "-b"], check=True
    )
    return device["udid"]


def bundle_digest(app):
    # Match the publisher's normalized file list, independent of the outer name.
    rows = []
    for path in app.rglob("*"):
        if path.name == ".DS_Store" or path.name.startswith("._"):
            continue
        if path.is_symlink():
            raise ValueError(f"Unexpected symlink in app: {path}")
        if path.is_dir():
            continue
        digest = hashlib.sha256()
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                digest.update(chunk)
        name = unicodedata.normalize("NFC", path.relative_to(app).as_posix())
        rows.append((name, digest.hexdigest()))
    return hashlib.sha256(json.dumps(sorted(rows), separators=(",", ":")).encode()).hexdigest()


def install(code, meta, udid):
    if not code.isascii() or not code.isalnum():
        raise ValueError(f"Invalid package code: {code}")
    source = ROOT / (code + SUFFIX)
    if source.is_symlink() or not source.is_dir():
        raise ValueError(f"Missing app: {source}")
    print(f"Installing {code}...", flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        app = Path(tmp) / source.name
        subprocess.run(["/usr/bin/ditto", str(source), str(app)], check=True)
        if bundle_digest(app) != meta["sha256"].lower():
            sys.exit(f"{code}: SHA-256 mismatch. Not installed.")
        info = plistlib.loads((app / "Info.plist").read_bytes())
        if info["CFBundleIdentifier"] != meta["bundleID"]:
            sys.exit(f"{code}: bundle ID mismatch. Not installed.")
        subprocess.run(["xcrun", "simctl", "install", udid, str(app)], check=True)
        print(f"Installed {code}.")


def main():
    parser = argparse.ArgumentParser(description="Install iOS simulator apps.")
    parser.add_argument("packages", nargs="*", help="Package codes, e.g. pbus pbuk")
    parser.add_argument("--device", metavar="UDID", help="Target simulator UDID")
    parser.add_argument("--all", action="store_true", help="Install all packages")
    args = parser.parse_args()

    manifest = json.loads((ROOT / "versions.json").read_text(encoding="utf-8"))
    packages = {
        name[:-len(SUFFIX)]: meta
        for name, meta in manifest.items() if name.endswith(SUFFIX)
    }
    if args.all and args.packages:
        parser.error("Use package codes or --all, not both.")
    codes = list(packages) if args.all else [p.upper() for p in args.packages]
    if not codes:
        print("Available packages:", " ".join(sorted(packages)))
        return
    for code in codes:
        if code not in packages:
            parser.error(f"Unknown package: {code}")

    udid = select_device(args.device)
    for code in dict.fromkeys(codes):
        install(code, packages[code], udid)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Error: {error}")
