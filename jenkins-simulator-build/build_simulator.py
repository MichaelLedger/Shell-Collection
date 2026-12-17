#!/usr/bin/env python3
"""Build one or more regional iOS apps from Jenkins or local checkouts."""

import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()


def parse_plan(text, apps):
    plan = {}
    for line in text.splitlines():
        if not line.strip():
            continue
        app, _, names = line.partition("=")
        app = app.strip()
        if app not in apps or not re.fullmatch(r"[A-Za-z0-9_-]+", app) or app in plan:
            sys.exit(f"Unknown or repeated app: {app!r}")
        schemes = [name.strip() for name in names.split(",")]
        for scheme in schemes:
            if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_. -]*", scheme):
                sys.exit(f"Invalid scheme for {app}: {scheme!r}")
        plan[app] = list(dict.fromkeys(schemes))
    if not plan:
        sys.exit("BUILD_PLAN must contain at least one app")
    return plan


def checkout(root, repo, branch, full_history=False):
    root.mkdir(parents=True, exist_ok=True)
    if not (root / ".git").exists():
        git(root, "init", "-q")
        git(root, "remote", "add", "origin", repo)
    if git(root, "remote", "get-url", "origin") != repo:
        sys.exit(f"Unexpected remote in {root}")
    git(root, "check-ref-format", "refs/heads/" + branch)
    depth = [] if full_history else ["--depth=1"]
    if full_history and git(root, "rev-parse", "--is-shallow-repository") == "true":
        depth = ["--unshallow"]
    git(root, "fetch", *depth, "--no-tags", "--no-recurse-submodules",
        "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}")
    git(root, "checkout", "--detach", f"refs/remotes/origin/{branch}")
    git(root, "submodule", "sync", "--recursive")
    git(root, "submodule", "update", "--init", "--recursive", "--depth=1")
    git(root, "lfs", "pull")


def verify_checkout(root, branch, mapping):
    git(root, "check-ref-format", "refs/heads/" + branch)
    head = git(root, "rev-parse", "HEAD")
    if head != git(root, "rev-parse", "--verify", "refs/remotes/origin/" + branch):
        sys.exit(f"Checkout {head} does not match origin/{branch}")
    print(f"{branch} {head}")
    pins = {}
    for entry in git(root, "ls-tree", "-rz", "HEAD").split("\0"):
        if entry.startswith("160000 "):
            info, path = entry.split("\t", 1)
            pins[path] = info.split()[-1]
    if not isinstance(mapping, dict) or mapping.keys() != pins.keys():
        sys.exit(f"SUBMODULE_BRANCH_MAPPING must map exactly {sorted(pins)}")
    for path, name in mapping.items():
        if not isinstance(name, str) or not name:
            sys.exit(f"Missing branch for {path}")
        repo = root / path
        ref = "refs/heads/" + name
        git(root, "check-ref-format", ref)
        if not (repo / ".git").exists() or git(repo, "rev-parse", "HEAD") != pins[path]:
            sys.exit(f"{path} must be checked out at {pins[path]}")
        tip = git(repo, "ls-remote", "--exit-code", "origin", ref).split()[0]
        if tip != pins[path]:
            print(f"WARNING {branch} {path} SDK mismatch: {name} points to {tip}. "
                  f"Building with pinned commit {pins[path]}.")
            continue
        print(f"{path} {name} {tip}")


# Match each Fastfile's set_build_num. PT also builds EasyTiles.
BUILD_OFFSETS = {"FP": 5200, "PB": 14200, "PT": 24000, "GC": 5200, "PA": 0}


def release_build_number(root, app):
    if app not in BUILD_OFFSETS:
        return None
    if git(root, "rev-parse", "--is-shallow-repository") != "false":
        sys.exit(f"{app} needs full Git history to calculate CFBundleVersion")
    count = int(git(root, "rev-list", "--count", "HEAD"))
    number = count - BUILD_OFFSETS[app]
    if number <= 0:
        sys.exit(f"Invalid {app} build number from {count} commits")
    print(f"{app} build {number} from {count} commits")
    return str(number)


def build_fingerprint(profile, entry, number, xcode):
    """Bind a verified ZIP record to its source, build settings and toolchain."""
    # The Git commit in entry includes the pinned gitlinks and Package.resolved.
    # A moving SDK branch tip is diagnostic only.
    inputs = [profile, entry, number, xcode, platform.machine(),
              hashlib.sha256(Path(__file__).read_bytes()).hexdigest()]
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def verify_keychain(executable, bundle_id):
    # Read the simulator entitlements from the single-architecture launcher.
    headers = subprocess.check_output(["xcrun", "otool", "-l", executable], text=True)
    section = re.search(r"sectname __entitlements\s+segname __TEXT\s+addr \S+\s+"
                        r"size (\S+)\s+offset (\d+)", headers)
    if not section:
        sys.exit(f"{bundle_id} has no simulator entitlements")
    with executable.open("rb") as binary:
        binary.seek(int(section[2]))
        entitlements = plistlib.loads(binary.read(int(section[1], 0)))
    app_id = entitlements.get("application-identifier", "")
    prefix, _, identifier = app_id.partition(".")
    groups = entitlements.get("keychain-access-groups", [])
    required = {app_id, prefix + ".com.planetart.common"}
    if bundle_id == "com.planetart.fpgifts.ww":
        required.add(prefix + ".com.planetart.common.uk")
    if (not prefix or identifier != bundle_id or not isinstance(groups, list)
            or not required.issubset(groups)):
        sys.exit(f"{bundle_id} lacks its app ID or shared Keychain groups")
    print("OK simulator signing and Keychain entitlements", app_id)


def build(project, scheme, output, archive, number=None):
    derived = output / "DerivedData" / scheme
    arch = platform.machine()
    # Xcode resolves packages during build using the checked-in Package.resolved.
    subprocess.run([
        "xcodebuild", "-project", project, "-scheme", scheme,
        "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
        "-derivedDataPath", derived, "-clonedSourcePackagesDirPath", output / "SourcePackages",
        "-onlyUsePackageVersionsFromResolvedFile", "ONLY_ACTIVE_ARCH=YES",
        f"ARCHS={arch}", "build",
    ], check=True)
    products = derived / "Build/Products/Debug-iphonesimulator"
    apps = list(products.glob("*.app"))
    if len(apps) != 1:
        sys.exit(f"Expected one simulator app in {products}, found {apps}")
    app = apps[0]
    with (app / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info["DTPlatformName"] != "iphonesimulator" or not (app / info["CFBundleExecutable"]).is_file():
        sys.exit(f"Invalid simulator product: {app}")
    # Plist edits invalidate signatures. Seal extensions before their containing app.
    for bundle in [*app.glob("PlugIns/*.appex"), app]:
        if number is not None:
            plist = bundle / "Info.plist"
            subprocess.run(["/usr/bin/plutil", "-replace", "CFBundleVersion", "-string", number, plist],
                           check=True)
            if plistlib.loads(plist.read_bytes())["CFBundleVersion"] != number:
                sys.exit(f"Incorrect CFBundleVersion in {plist}")
            subprocess.run(["codesign", "--force", "--sign", "-",
                            "--preserve-metadata=identifier,entitlements,flags", bundle], check=True)
        subprocess.run(["codesign", "--verify", "--strict", bundle], check=True)
    verify_keychain(app / info["CFBundleExecutable"], info["CFBundleIdentifier"])
    archive.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["ditto", "-c", "-k", "--keepParent", app, archive], check=True)
    print(f"Packaged {info['CFBundleIdentifier']} in {archive}")


def prepare(workspace, app, config, schemes):
    project = Path(config["PROJECT_PATH"])
    branch = config["MAIN_BRANCH"]
    # An absolute path selects an existing local checkout. Never switch it.
    if project.is_absolute():
        root = Path(git(project.parent, "rev-parse", "--show-toplevel"))
    else:
        root = workspace / "sources" / app
        checkout(root, config["REPOSITORY"], branch, full_history=app in BUILD_OFFSETS)
        project = root / project
    if project.suffix != ".xcodeproj" or not (project / "project.pbxproj").is_file():
        sys.exit(f"Invalid PROJECT_PATH: {project}")
    verify_checkout(root, branch, config.get("SUBMODULE_BRANCH_MAPPING", {}))
    for scheme in schemes:
        if not (project / "xcshareddata/xcschemes" / f"{scheme}.xcscheme").is_file():
            sys.exit(f"No shared scheme {scheme} in {project}")
    return project


def main():
    workspace = Path(os.environ.get("WORKSPACE", ".")).resolve()
    apps = json.loads(os.environ["APP_CONFIG"])
    plan = parse_plan(os.environ["BUILD_PLAN"], apps)
    projects = {app: prepare(workspace, app, apps[app], schemes)
                for app, schemes in plan.items()}
    output = workspace / "build"
    archives = output / "simulator"
    # Jenkins archives this directory. Exclude ZIPs left by earlier selections.
    if "JENKINS_URL" in os.environ:
        for previous in archives.glob("*.app.zip"):
            previous.unlink()
    for app, schemes in plan.items():
        number = release_build_number(projects[app].parent, app)
        for scheme in schemes:
            print(f"Building {app} / {scheme}")
            archive = archives / f"{app}-{scheme}-{platform.machine()}.app.zip"
            build(projects[app], scheme, output / app, archive, number)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
    except (KeyError, ValueError, OSError) as error:
        sys.exit(f"Build configuration or output error: {error}")
