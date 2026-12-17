"""Stage signed simulator bundles and replace them on a mounted SMB share."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import shutil
import stat
import subprocess
import tempfile
import time
import unicodedata
import zipfile


def manifest_hash(items):
    rows = sorted((unicodedata.normalize("NFC", path), checksum) for path, checksum in items)
    return hashlib.sha256(json.dumps(rows, separators=(",", ":")).encode()).hexdigest()


def bundle_digest(app):
    """Hash the actual files, excluding only Finder and AppleDouble metadata."""
    def read(path):
        if path.is_symlink():
            raise ValueError(f"Unexpected link {path}")
        h = hashlib.sha256()
        with path.open("rb") as f:
            for data in iter(lambda: f.read(1024 * 1024), b""):
                h.update(data)
        return path.relative_to(app).as_posix(), h.hexdigest()

    def files(folder):
        with os.scandir(folder) as entries:
            for entry in entries:
                if entry.name == ".DS_Store" or entry.name.startswith("._"):
                    continue
                if entry.is_symlink():
                    raise ValueError(f"Unexpected link {entry.name}")
                if entry.is_dir():
                    yield from files(Path(entry.path))
                else:
                    yield Path(entry.path)

    if app.is_symlink() or not app.is_dir():
        raise ValueError(f"Expected app directory {app}")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    executable = info["CFBundleExecutable"]
    if Path(executable).name != executable or not os.access(app / executable, os.X_OK):
        raise ValueError("Missing or non-executable app launcher")
    with ThreadPoolExecutor(12) as pool:
        return manifest_hash(pool.map(read, files(app)))


def verify_signature(app):
    for bundle in [*app.glob("PlugIns/*.appex"), app]:
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", bundle],
                       check=True, timeout=240)


def write_member(dest, data, executable):
    with dest.open("xb") as out:
        out.write(data)
    if executable and not os.access(dest, os.X_OK):
        dest.chmod(0o755)


def unpack(archive, app, write=True):
    """Read each member once, serially. Only the SMB writes run concurrently."""
    hashes = []
    with zipfile.ZipFile(archive) as z, ThreadPoolExecutor(12) as pool:
        members = {}
        dirs = set()
        roots = set()
        for item in z.infolist():
            path = PurePosixPath(item.filename)
            if (not path.parts or path.is_absolute() or ".." in path.parts
                    or stat.S_ISLNK(item.external_attr >> 16)):
                raise ValueError(f"Unsafe ZIP member {path}")
            roots.add(path.parts[0])
            dest = app.joinpath(*path.parts[1:])
            if item.is_dir():
                dirs.add(dest)
            else:
                if dest == app or dest in members:
                    raise ValueError(f"Invalid ZIP member {path}")
                members[dest] = item
                dirs.add(dest.parent)
        if len(roots) != 1 or not roots.pop().endswith(".app") or app / "Info.plist" not in members:
            raise ValueError("Expected one simulator app")
        if write:
            app.mkdir()
            for depth in sorted({len(d.parts) for d in dirs}):
                list(pool.map(Path.mkdir, [d for d in dirs if len(d.parts) == depth and d != app]))
        jobs = []
        for dest, item in members.items():
            data = z.read(item)
            hashes.append((dest.relative_to(app).as_posix(), hashlib.sha256(data).hexdigest()))
            if write:
                jobs.append(pool.submit(write_member, dest, data, (item.external_attr >> 16) & 0o111))
                if len(jobs) >= 64:
                    for job in jobs:
                        job.result()
                    jobs.clear()
        for job in jobs:
            job.result()
    return manifest_hash(hashes)


def upload_zip(archive, uploaded):
    digest = hashlib.sha256()
    with archive.open("rb") as src, uploaded.open("xb") as dst:
        for chunk in iter(lambda: src.read(4 * 1024 * 1024), b""):
            digest.update(chunk)
            dst.write(chunk)
    return digest.digest()


def stage_bundle(archive, target):
    stage = Path(tempfile.mkdtemp(prefix=".upload-", dir=target.parent))
    app = stage / target.name
    uploaded = stage / "package.zip"
    try:
        print("Publishing ZIP to SMB", target.name)
        checksum = upload_zip(archive, uploaded)
        # Read SMB once. Extract the exact bytes we verified, without network seeks.
        with tempfile.TemporaryFile() as verified:
            digest = hashlib.sha256()
            with uploaded.open("rb") as src:
                for chunk in iter(lambda: src.read(4 * 1024 * 1024), b""):
                    digest.update(chunk)
                    verified.write(chunk)
            if digest.digest() != checksum:
                raise ValueError("SMB ZIP checksum mismatch")
            verified.seek(0)
            print("Publishing verified ZIP contents to SMB", target.name)
            expected = unpack(verified, app)
        if bundle_digest(app) != expected:
            raise ValueError("Staged bundle checksum mismatch")
        verify_signature(app)
        return app, expected
    except Exception:
        shutil.rmtree(stage, ignore_errors=True)
        raise


def install_bundle(app, target):
    """SMB cannot replace a populated directory directly. Keep a rollback copy."""
    backup = target.with_name("." + target.name + ".previous")
    if target.is_symlink() or backup.is_symlink():
        raise ValueError("Unsafe bundle destination")
    if backup.exists():
        if not target.exists():
            backup.rename(target)
        else:
            raise ValueError(f"Previous backup still pending for {target.name}")
    if target.exists():
        if not target.is_dir():
            raise ValueError(f"Expected app directory {target}")
        target.rename(backup)
    try:
        app.rename(target)
    except Exception:
        if backup.exists() and not target.exists():
            backup.rename(target)
        raise
    try:
        (app.parent / "package.zip").unlink()
        app.parent.rmdir()
    except OSError as exc:
        print("WARNING SMB ZIP cleanup", target.name, exc)


def clear_previous(target, entry, verified=False):
    """Discard a rollback directory only after the replacement is indexed."""
    backup = target.with_name("." + target.name + ".previous")
    if not backup.exists():
        return
    if backup.is_symlink() or not backup.is_dir() or target.is_symlink() or not target.is_dir():
        raise ValueError(f"Unsafe cleanup paths for {target.name}")
    # A leftover from another run needs a fresh check. New and recovered
    # replacements already passed a full digest check in this run.
    if not verified and bundle_digest(target) != entry["sha256"]:
        raise ValueError(f"Unverified replacement for {target.name}")
    identity = target.stat(), backup.stat()
    delays = (0, 2, 5)
    for attempt, delay in enumerate(delays, 1):
        if delay:
            time.sleep(delay)
        if not all(os.path.samestat(path.lstat(), saved)
                   for path, saved in zip((target, backup), identity)):
            raise ValueError(f"Cleanup paths changed for {target.name}")
        try:
            shutil.rmtree(backup)
            print("Clearing SMB backup succeeded", backup.name)
            return
        except OSError as exc:
            if attempt == len(delays):
                raise
            print("WARNING SMB backup cleanup retry", backup.name, exc)
